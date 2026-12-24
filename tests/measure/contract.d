/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * What programs ask of the kernel, by name. Each line of output is "kind|name|program".
 * Runs on stock FreeBSD, from init's first script until it is interrupted.
 */
#pragma D option quiet
#pragma D option aggsize=16m
#pragma D option dynvarsize=16m
#pragma D option strsize=256

BEGIN { printf("ready\n"); }

syscall:::entry
/pid != $pid/
{ @seen["syscall", probefunc, execname] = count(); }

syscall:::return
/pid != $pid && errno > 0/
{ @seen["error", strjoin(probefunc, strjoin(" ", lltostr(errno))), execname] = count(); }

/* sysctl: the node that the kernel found, whichever way the program named it. */
syscall::__sysctl:entry, syscall::__sysctlbyname:entry
/pid != $pid/
{ self->sysctl = 1; }

fbt::sysctl_root_handler_locked:entry
/self->sysctl/
{
	this->node = (struct sysctl_oid *)arg0;
	this->name = stringof(this->node->oid_name);
	this->write = ((struct sysctl_req *)arg3)->newptr != 0;
	this->list = (uintptr_t)this->node->oid_parent;
}
/* D has no loops, so one clause for each level up. No node is deeper than eight. */
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl && this->list != (uintptr_t)&`sysctl__children/
{
	this->node = (struct sysctl_oid *)this->list;
	this->name = strjoin(stringof(this->node->oid_name), strjoin(".", this->name));
	this->list = (uintptr_t)this->node->oid_parent;
}
fbt::sysctl_root_handler_locked:entry
/self->sysctl/
{ @seen[this->write ? "sysctl-write" : "sysctl", this->name, execname] = count(); }

syscall::__sysctl:return
{ self->sysctl = 0; }

syscall::__sysctlbyname:return
{ self->sysctl = 0; }

/*
 * Names that stock does not have. Programs probe for them, and must be told so. The
 * lookup cuts the name up as it goes, so it is copied first.
 */
fbt::name2oid:entry
/self->sysctl/
{ self->name = stringof((char *)arg0); }
fbt::name2oid:return
/self->sysctl && arg1 == ENOENT/
{ @seen["sysctl-missing", self->name, execname] = count(); }
fbt::name2oid:return
{ self->name = 0; }

syscall::ioctl:entry
/pid != $pid/
{ self->command = (uint32_t)arg1; }
syscall::ioctl:return
/self->command/
{
	@seen[errno ? "ioctl-failed" : "ioctl", lltostr((int64_t)self->command, 16), execname] = count();
	self->command = 0;
}

fbt::devfs_open:entry
/pid != $pid/
{ @seen["device", stringof(((struct vop_open_args *)arg0)->a_vp->v_rdev->si_name), execname] = count(); }

fbt::vfs_domount:entry
/pid != $pid/
{ @seen["mount", stringof((char *)arg1), execname] = count(); }

/* Calls that are many calls in one. */
syscall::fcntl:entry, syscall::_umtx_op:entry
/pid != $pid/
{ @seen["operation", strjoin(probefunc, strjoin(" ", lltostr(arg1))), execname] = count(); }
syscall::sysarch:entry, syscall::clock_gettime:entry, syscall::kenv:entry
/pid != $pid/
{ @seen["operation", strjoin(probefunc, strjoin(" ", lltostr(arg0))), execname] = count(); }
syscall::procctl:entry, syscall::madvise:entry
/pid != $pid/
{ @seen["operation", strjoin(probefunc, strjoin(" ", lltostr(arg2))), execname] = count(); }
syscall::mmap:entry
/pid != $pid/
{ @seen["operation", strjoin("mmap flags ", lltostr((int64_t)(uint32_t)arg3, 16)), execname] = count(); }
syscall::setsockopt:entry, syscall::getsockopt:entry
/pid != $pid/
{ @seen["operation", strjoin(probefunc, strjoin(" ", strjoin(lltostr(arg1), strjoin(" ", lltostr(arg2))))), execname] = count(); }
syscall::socket:entry
/pid != $pid/
{
	/* Without the flags in the type. */
	@seen["operation", strjoin("socket ", strjoin(lltostr(arg0), strjoin(" ",
	    strjoin(lltostr(arg1 & 0xffff), strjoin(" ", lltostr(arg2)))))), execname] = count();
}

/* Read at the return, when the page with the string is in memory. */
syscall::kldload:entry, syscall::modfind:entry
/pid != $pid/
{ self->file = arg0; }
syscall::kldload:return, syscall::modfind:return
/self->file/
{ @seen["module", copyinstr(self->file), execname] = count(); self->file = 0; }

END { printa("%s|%s|%s\n", @seen); }
