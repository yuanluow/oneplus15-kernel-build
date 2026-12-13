/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Built-in UID hiding for getpriority/setpriority/ioprio_get/ioprio_set (PRIO_USER),
 * two complementary layers:
 *
 * 1. What to hide: fgetpriority v0.0.4 (https://github.com/aerath-stuff/fgetpriority,
 *    tag v0.0.4 / be4ea47, GPL-2.0, by xx and frknkrc44). A seccomp-confined app
 *    (uid >= 10000) asking about another app's UID is told the user does not exist.
 *    fgp_should_hide() follows getpriority_should_swap() in its kernel/routine.h.
 *
 * 2. Who counts as the same app (the idea of HMA UID Fake: rules come from the app a
 *    process was born from; written here from scratch). fgetpriority alone treats an
 *    isolated process (uid 90000-99999) as a stranger to its own app, because Android
 *    does not run isolated processes in their own user namespace, so the
 *    namespace-based mapping above never fires. An app and its isolated services
 *    could then not see each other, which stock never does and which detectors probe
 *    (two isolated services querying across processes). fgp_peer_allowed() decides
 *    whether an isolated process belongs to an app by the app code it runs: it maps
 *    /data/app/<...>/<pkg>-<...>/<name>.apk, and /data/user_de/<user>/<pkg> is owned by that
 *    app's UID. Those APK paths are random and not listable by apps, so an app cannot
 *    claim to be another one it does not already know the location of.
 *
 * The four syscalls take rcu_read_lock() before looking a user up, so layer 2 (which
 * walks memory maps and paths, and may sleep) runs at syscall entry; the call sites
 * then call fgp_find_user(uid, peer) instead of find_user(uid).
 * find_user() itself stays stock. Root, system and the app's own UID are untouched.
 */
#ifndef _LINUX_FGETPRIORITY_H
#define _LINUX_FGETPRIORITY_H

#include <linux/cred.h>
#include <linux/dcache.h>
#include <linux/err.h>
#include <linux/fs.h>
#include <linux/init_task.h>
#include <linux/limits.h>
#include <linux/mm.h>
#include <linux/mmap_lock.h>
#include <linux/namei.h>
#include <linux/path.h>
#include <linux/rcupdate.h>
#include <linux/sched.h>
#include <linux/sched/mm.h>
#include <linux/sched/signal.h>
#include <linux/sched/task.h>
#include <linux/sched/user.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/uidgid.h>
#include <linux/user_namespace.h>

#define FGP_MIN_APP_UID		10000
#define FGP_MIN_ISOLATED_UID	90000
#define FGP_PER_USER_RANGE	100000
#define FGP_MAX_PKGS		8
#define FGP_PKG_LEN		160

static inline bool fgp_seccomp_on(void)
{
#ifdef TIF_SECCOMP
	return test_thread_flag(TIF_SECCOMP);
#elif defined(CONFIG_SECCOMP)
	return current->seccomp.mode != 0;
#else
	return false;
#endif
}

/* ---------------------------------------------------------------- layer 1: fgetpriority v0.0.4 */

/* Isolated processes in their own user namespace: map them to the host UID. */
static inline int fgp_isolated_to_host(int id)
{
	struct user_namespace *ns = current_user_ns();

	if (ns && ns != &init_user_ns) {
		kuid_t host = make_kuid(ns, 0);

		if (uid_valid(host))
			id = (int)from_kuid(&init_user_ns, host);
	}
	return id;
}

static inline bool fgp_should_hide(kuid_t kuid)
{
	int who = (int)__kuid_val(kuid);
	int cuid = (int)__kuid_val(current_uid());

	if (likely(!fgp_seccomp_on()))
		return false;
	if (cuid < FGP_MIN_APP_UID || who < FGP_MIN_APP_UID)
		return false;

	if (cuid >= FGP_PER_USER_RANGE)
		cuid %= FGP_PER_USER_RANGE;
	if (cuid >= FGP_MIN_ISOLATED_UID)
		cuid = fgp_isolated_to_host(cuid);

	if (who >= FGP_MIN_ISOLATED_UID)
		who = fgp_isolated_to_host(who);
	if (who >= FGP_PER_USER_RANGE)
		who %= FGP_PER_USER_RANGE;

	return cuid != who;
}

/* ---------------------------------------------------------------- layer 2: same-app peers */

/* "/data/app/~~r==/com.foo-r==/base.apk" (or "/data/app/com.foo-1/x.apk") -> "com.foo" */
static bool fgp_pkg_from_apk_path(const char *p, char *pkg, size_t len)
{
	const char *file, *dir, *dash = NULL, *c;
	size_t n;

	if (strncmp(p, "/data/app/", 10))
		return false;
	file = strrchr(p, '/');
	n = strlen(file);
	if (n < 5 || strcmp(file + n - 4, ".apk"))
		return false;
	for (dir = file; dir > p + 10 && dir[-1] != '/'; dir--)
		;
	/* package names have no '-'; the random suffix after it may (base64url) */
	for (c = dir; c < file && !dash; c++)
		if (*c == '-')
			dash = c;
	if (!dash || dash == dir || (size_t)(dash - dir) >= len)
		return false;
	for (c = dir; c < dash; c++)
		if (!((*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') ||
		      (*c >= '0' && *c <= '9') || *c == '.' || *c == '_'))
			return false;
	memcpy(pkg, dir, dash - dir);
	pkg[dash - dir] = '\0';
	return true;
}

/* Package names of the APKs mapped in @mm (at most FGP_MAX_PKGS, no duplicates). */
static int fgp_mm_packages(struct mm_struct *mm, char (*pkgs)[FGP_PKG_LEN])
{
	struct vm_area_struct *vma;
	char *buf, pkg[FGP_PKG_LEN];
	int n = 0, i;

	buf = kmalloc(PATH_MAX, GFP_KERNEL);
	if (!buf)
		return 0;
	if (mmap_read_lock_killable(mm)) {
		kfree(buf);
		return 0;
	}
	{
		VMA_ITERATOR(vmi, mm, 0);

		for_each_vma(vmi, vma) {
			struct file *f = vma->vm_file;
			const struct qstr *name;
			char *p;

			if (!f)
				continue;
			name = &f->f_path.dentry->d_name;
			if (name->len < 5 || memcmp(name->name + name->len - 4, ".apk", 4))
				continue;
			p = d_path(&f->f_path, buf, PATH_MAX);
			if (IS_ERR(p) || !fgp_pkg_from_apk_path(p, pkg, sizeof(pkg)))
				continue;
			for (i = 0; i < n && strcmp(pkgs[i], pkg); i++)
				;
			if (i < n)
				continue;
			strscpy(pkgs[n++], pkg, FGP_PKG_LEN);
			if (n == FGP_MAX_PKGS)
				break;
		}
	}
	mmap_read_unlock(mm);
	kfree(buf);
	return n;
}

/* Does @mm run the code of the app with UID @uid? Path lookups run as init, after
 * the mmap lock is dropped (i_rwsem nests outside mmap_lock elsewhere). */
static bool fgp_mm_runs_app(struct mm_struct *mm, uid_t uid)
{
	char (*pkgs)[FGP_PKG_LEN];
	const struct cred *old;
	bool ok = false;
	int n, i;

	pkgs = kmalloc_array(FGP_MAX_PKGS, FGP_PKG_LEN, GFP_KERNEL);
	if (!pkgs)
		return false;
	n = fgp_mm_packages(mm, pkgs);
	if (n) {
		old = override_creds(&init_cred);
		for (i = 0; i < n && !ok; i++) {
			char *dir = kasprintf(GFP_KERNEL, "/data/user_de/%u/%s",
					      uid / FGP_PER_USER_RANGE, pkgs[i]);
			struct path path;

			if (!dir)
				break;
			if (!kern_path(dir, LOOKUP_FOLLOW, &path)) {
				ok = uid_eq(d_inode(path.dentry)->i_uid, make_kuid(&init_user_ns, uid));
				path_put(&path);
			}
			kfree(dir);
		}
		revert_creds(old);
	}
	kfree(pkgs);
	return ok;
}

/* Is some live process with isolated UID @iso running the code of app @app? */
static bool fgp_isolated_uid_runs_app(uid_t iso, uid_t app)
{
	kuid_t kiso = make_kuid(&init_user_ns, iso);
	struct task_struct *p, *t = NULL;
	struct mm_struct *mm;
	bool ok;

	rcu_read_lock();
	for_each_process(p) {
		if (uid_eq(task_uid(p), kiso) && !(p->flags & PF_KTHREAD)) {
			t = p;
			get_task_struct(t);
			break;
		}
	}
	rcu_read_unlock();
	if (!t)
		return false;
	mm = get_task_mm(t);
	put_task_struct(t);
	if (!mm)
		return false;
	ok = fgp_mm_runs_app(mm, app);
	mmput(mm);
	return ok;
}

/*
 * Called at syscall entry (may sleep). True when the caller and @who are an app and
 * one of its own isolated processes, in either direction: then the lookup is left
 * stock. App<->app is layer 1's call; isolated<->isolated stays hidden.
 */
static bool fgp_peer_allowed(bool user_query, int who)
{
	int cuid = (int)__kuid_val(current_uid());
	bool c_iso, w_iso;

	if (!user_query || !fgp_seccomp_on())
		return false;
	if (cuid < FGP_MIN_APP_UID || who < FGP_MIN_APP_UID)
		return false;
	c_iso = cuid % FGP_PER_USER_RANGE >= FGP_MIN_ISOLATED_UID;
	w_iso = who % FGP_PER_USER_RANGE >= FGP_MIN_ISOLATED_UID;
	if (c_iso == w_iso || cuid / FGP_PER_USER_RANGE != who / FGP_PER_USER_RANGE)
		return false;
	if (c_iso)
		return current->mm && fgp_mm_runs_app(current->mm, who);
	return fgp_isolated_uid_runs_app(who, cuid);
}

/* Do the lookup either way so both outcomes cost the same. */
static inline struct user_struct *fgp_find_user(kuid_t uid, bool peer)
{
	bool hide = !peer && fgp_should_hide(uid);
	struct user_struct *user = find_user(uid);

	if (hide && user) {
		free_uid(user);
		user = NULL;
	}
	return user;
}

#endif /* _LINUX_FGETPRIORITY_H */
