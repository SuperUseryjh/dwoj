; ============================================================================
; dwoj-sandbox - DWOJ judging sandbox
;
; Pure x86-64 assembly (NASM) talking to syscalls directly: no libc, no dynamic
; linking, a few KB static ELF. Linux only. Works roughly like docker:
;
;   unshare(CLONE_NEWUSER)  -> write uid_map/gid_map (map self to 0 when non-root)
;   unshare(NEWPID|NEWNET|NEWUTS|NEWIPC)
;   cgroup v2 limits (memory.max / pids.max / cpu.max, best effort)
;   fork -> child becomes PID 1 of the new PID namespace
;   child: unshare(CLONE_NEWNS) -> pivot_root into an empty directory
;           /dev        = read-only bind of host /dev
;           /proc       = fresh procfs (only this namespace is visible)
;           /tmp /work  = private tmpfs
;           /usr /bin /lib /etc ... = read-only bind of the host directory
;   submission is copied from the host path to /work/main.<ext>
;   (no host directory is ever mounted writable)
;   setrlimit(CPU/AS/FSIZE/NOFILE/NPROC/CORE/STACK)
;   seccomp-bpf: drop every network socket (only AF_UNIX allowed), deny
;   ptrace/mount/bpf and friends
;   execve(interpreter, args..., /work/main.<ext>)
;
; Parent: wait4() the child, reclaim cgroup and temp directories, then propagate
; the exit status to the caller. Killing PID 1 of the new namespace makes the
; kernel wipe every process inside it, so one kill from outside is enough.
;
; Usage:
;   dwoj-sandbox <cpu_sec> <mem_mb> <fsize_mb> <ext> <host_code_path> <interp> [interp args...]
;
; Example:
;   dwoj-sandbox 5 256 8 py /opt/dwoj/data/x/solution.py \
;                /usr/bin/python3 -I -S /work/main.py
;
; Build: see build.sh in the same directory
; ============================================================================

BITS 64
default rel

; ---------------------------------------------------------------- syscalls
%define SYS_read            0
%define SYS_write           1
%define SYS_open            2
%define SYS_close           3
%define SYS_getpid          39
%define SYS_fork            57
%define SYS_execve          59
%define SYS_exit_group      231
%define SYS_wait4           61
%define SYS_chdir           80
%define SYS_mkdir           83
%define SYS_rmdir           84
%define SYS_pivot_root      155
%define SYS_prctl           157
%define SYS_setrlimit       160
%define SYS_mount           165
%define SYS_umount2         166
%define SYS_unshare         272
%define SYS_getuid          102
%define SYS_getgid          104

; ------------------------------------------------------------ mount flags
%define MS_RDONLY           1
%define MS_NOSUID           2
%define MS_NODEV            4
%define MS_NOEXEC           8
%define MS_REMOUNT          32
%define MS_BIND             4096
%define MS_REC              16384
%define MS_PRIVATE          262144
%define MNT_DETACH          2

; ------------------------------------------------------------ clone flags
%define CLONE_NEWNS         0x00020000
%define CLONE_NEWPID        0x20000000
%define CLONE_NEWNET        0x40000000
%define CLONE_NEWUTS        0x04000000
%define CLONE_NEWIPC        0x08000000
%define CLONE_NEWUSER       0x10000000

; ----------------------------------------------------------- rlimit ids
%define RLIMIT_CPU          0
%define RLIMIT_FSIZE        1
%define RLIMIT_STACK        3
%define RLIMIT_CORE         4
%define RLIMIT_NPROC        6
%define RLIMIT_NOFILE       7
%define RLIMIT_AS           9

; ---------------------------------------------------------------- O_*
%define O_WRONLY            1
%define O_CREAT             64
%define O_TRUNC             512

; ---------------------------------------------------------------- prctl
%define PR_SET_NO_NEW_PRIVS 38
%define PR_SET_SECCOMP      22
%define PR_SET_PDEATHSIG    1
%define SECCOMP_MODE_FILTER 2

; ============================================================================
section .text
global _start

_start:
    mov     r12, [rsp]                 ; argc
    lea     r13, [rsp + 8]             ; argv

    cmp     r12, 7
    jl      usage_exit

    mov     rdi, [r13 + 8]
    call    parse_u64
    mov     [cpu_sec], rax
    mov     rdi, [r13 + 16]
    call    parse_u64
    mov     [mem_mb], rax
    mov     rdi, [r13 + 24]
    call    parse_u64
    mov     [fsize_mb], rax

    mov     rax, [r13 + 32]
    mov     [opt_ext], rax
    mov     rax, [r13 + 40]
    mov     [opt_code], rax
    mov     rax, [r13 + 48]
    mov     [opt_interp], rax
    add     r13, 48
    mov     [opt_iargv], r13

    mov     eax, SYS_getpid
    syscall
    mov     [host_pid], rax
    mov     eax, SYS_getuid
    syscall
    mov     [host_uid], rax
    mov     eax, SYS_getgid
    syscall
    mov     [host_gid], rax

    ; fall back to sane defaults so a zero value cannot disable a rlimit
    cmp     qword [cpu_sec], 0
    jne     .c_ok
    mov     qword [cpu_sec], 5
.c_ok:
    cmp     qword [mem_mb], 0
    jne     .m_ok
    mov     qword [mem_mb], 256
.m_ok:
    cmp     qword [fsize_mb], 0
    jne     .f_ok
    mov     qword [fsize_mb], 8
.f_ok:

    ; build /tmp/.dwoj-root-<pid>
    lea     rdi, [rootdir]
    lea     rsi, [str_root_prefix]
    call    str_copy
    mov     rdi, rax
    mov     rax, [host_pid]
    call    u64_append

    ; build /sys/fs/cgroup/dwoj-<pid>
    lea     rdi, [cgdir]
    lea     rsi, [str_cg_prefix]
    call    str_copy
    mov     rdi, rax
    mov     rax, [host_pid]
    call    u64_append

    ; pre-create <root> and the mount targets (on host /tmp, writable)
    lea     rdi, [rootdir]
    mov     esi, 0755
    call    mk_dir
    lea     rsi, [str_dev]
    call    path_of
    mov     rdi, rax
    mov     esi, 0755
    call    mk_dir
    lea     rsi, [str_proc]
    call    path_of
    mov     rdi, rax
    mov     esi, 0755
    call    mk_dir
    lea     rsi, [str_tmp]
    call    path_of
    mov     rdi, rax
    mov     esi, 0755
    call    mk_dir
    lea     rsi, [str_work]
    call    path_of
    mov     rdi, rax
    mov     esi, 0755
    call    mk_dir

    ; ---- 1) user namespace: created when non-root, mapping self to uid 0
    cmp     qword [host_uid], 0
    je      .no_userns
    mov     edi, CLONE_NEWUSER
    mov     eax, SYS_unshare
    syscall
    test    rax, rax
    js      err_userns_exit
    call    setup_id_map
    test    rax, rax
    jnz     err_uidmap_exit
.no_userns:

    ; ---- 2) PID / network / UTS / IPC namespaces
    mov     edi, CLONE_NEWPID | CLONE_NEWNET | CLONE_NEWUTS | CLONE_NEWIPC
    mov     eax, SYS_unshare
    syscall
    test    rax, rax
    js      err_ns_exit

    ; ---- 3) cgroup v2 limits (skipped when not permitted, rlimit still applies)
    call    setup_cgroup

    ; ---- 4) fork: the child becomes PID 1 of the new PID namespace
    mov     eax, SYS_fork
    syscall
    test    rax, rax
    js      err_fork_exit
    jz      child_main

; --------------------------------------------------------------------------
; Parent: wait for the child, clean up, propagate the exit status
; --------------------------------------------------------------------------
parent_wait:
.wait:
    xor     edi, edi
    lea     rsi, [wait_status]
    xor     edx, edx
    xor     r10d, r10d
    mov     eax, SYS_wait4
    syscall
    cmp     rax, -4                    ; -EINTR
    je      .wait

    ; move ourselves back to the cgroup root, then drop the temp cgroup
    lea     rdi, [pidval]
    mov     rax, [host_pid]
    call    u64_append
    lea     rdi, [str_cg_root_procs]
    lea     rsi, [pidval]
    call    write_file_value
    lea     rdi, [cgdir]
    mov     eax, SYS_rmdir
    syscall

    ; remove the now empty directories under <root>, then <root> itself
    lea     r14, [cleanup_table]
.clean:
    mov     rsi, [r14]
    test    rsi, rsi
    jz      .cleaned
    call    path_of
    mov     rdi, rax
    mov     eax, SYS_rmdir
    syscall
    add     r14, 8
    jmp     .clean
.cleaned:
    lea     rdi, [rootdir]
    mov     eax, SYS_rmdir
    syscall

    ; exit code: low 8 bits on normal exit, 128+signo when killed by a signal
    mov     eax, [wait_status]
    mov     ecx, eax
    and     ecx, 0x7f
    test    ecx, ecx
    jz      .normal
    and     eax, 0x7f
    add     eax, 128
    jmp     .bye
.normal:
    shr     eax, 8
    and     eax, 0xff
.bye:
    mov     edi, eax
    mov     eax, SYS_exit_group
    syscall

usage_exit:
    lea     rsi, [msg_usage]
    jmp     die

err_userns_exit:
    lea     rsi, [msg_err_userns]
    jmp     die

err_uidmap_exit:
    lea     rsi, [msg_err_uidmap]
    jmp     die

err_ns_exit:
    lea     rsi, [msg_err_ns]
    jmp     die

err_fork_exit:
    lea     rsi, [msg_err_fork]
    jmp     die

; --------------------------------------------------------------------------
; Child: build the rootfs, apply limits, install seccomp, exec
; --------------------------------------------------------------------------
child_main:
    ; 0) if the outer process dies or gets killed, PID 1 of this namespace
    ;    receives SIGKILL and the kernel wipes everything left behind
    mov     edi, PR_SET_PDEATHSIG
    mov     esi, 9                     ; SIGKILL
    xor     edx, edx
    xor     r10d, r10d
    xor     r8d, r8d
    mov     eax, SYS_prctl
    syscall

    ; 1) private mount namespace; the parent is unaffected
    mov     edi, CLONE_NEWNS
    mov     eax, SYS_unshare
    syscall
    test    rax, rax
    js      .err_ns

    ; 2) make the root mount private so host mounts are never touched
    xor     edi, edi
    lea     rsi, [str_slash]
    xor     edx, edx
    mov     r10d, MS_REC | MS_PRIVATE
    xor     r8d, r8d
    mov     eax, SYS_mount
    syscall

    ; 3) self bind <root> -> it becomes a mount point (required by pivot_root)
    lea     rdi, [rootdir]
    lea     rsi, [rootdir]
    xor     edx, edx
    mov     r10d, MS_BIND
    xor     r8d, r8d
    mov     eax, SYS_mount
    syscall
    test    rax, rax
    js      .err_mount

    ; 4) bind each host top-level directory read-only into <root>
    ;    (a non-recursive bind of "/" is rejected by the kernel inside an
    ;     unprivileged user namespace, so the directories are bound one by one)
    lea     r14, [bind_table]
.bind_loop:
    mov     r15, [r14]
    test    r15, r15
    jz      .bind_done

    mov     rsi, r15
    call    path_of
    mov     rdi, rax
    mov     esi, 0755
    call    mk_dir

    mov     rsi, r15
    call    path_of
    mov     rsi, rax
    mov     rdi, r15
    xor     edx, edx
    mov     r10d, MS_BIND
    xor     r8d, r8d
    mov     eax, SYS_mount
    syscall
    test    rax, rax
    js      .bind_next              ; skip directories missing on the host

    mov     rsi, r15
    call    path_of
    mov     rsi, rax
    xor     edi, edi
    xor     edx, edx
    mov     r10d, MS_REMOUNT | MS_BIND | MS_RDONLY
    xor     r8d, r8d
    mov     eax, SYS_mount
    syscall
.bind_next:
    add     r14, 8
    jmp     .bind_loop
.bind_done:

    ; 5) fresh procfs (exposes this PID namespace only)
    lea     rsi, [str_proc]
    call    path_of
    mov     rsi, rax
    lea     rdi, [str_procfs]
    lea     rdx, [str_procfs]
    mov     r10d, MS_NOSUID | MS_NODEV | MS_NOEXEC
    xor     r8d, r8d
    mov     eax, SYS_mount
    syscall
    test    rax, rax
    js      .err_mount

    ; 6) private /tmp (tmpfs, 16 MB)
    lea     rsi, [str_tmp]
    call    path_of
    mov     rsi, rax
    lea     rdi, [str_tmpfs]
    lea     rdx, [str_tmpfs]
    mov     r10d, MS_NOSUID | MS_NODEV
    lea     r8, [str_tmp_opts]
    mov     eax, SYS_mount
    syscall
    test    rax, rax
    js      .err_mount

    ; 7) private /work (tmpfs, 32 MB, working directory of the submission)
    lea     rsi, [str_work]
    call    path_of
    mov     rsi, rax
    lea     rdi, [str_tmpfs]
    lea     rdx, [str_tmpfs]
    mov     r10d, MS_NOSUID | MS_NODEV
    lea     r8, [str_work_opts]
    mov     eax, SYS_mount
    syscall
    test    rax, rax
    js      .err_mount

    ; 8) copy the submission into <root>/work/main.<ext> (source then hidden)
    lea     rdi, [pathbuf]
    lea     rsi, [rootdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_work_main]
    call    str_copy
    mov     rdi, rax
    mov     rsi, [opt_ext]
    call    str_copy

    mov     rdi, [opt_code]
    xor     esi, esi
    xor     edx, edx
    mov     eax, SYS_open
    syscall
    test    rax, rax
    js      .err_code
    mov     r12d, eax

    lea     rdi, [pathbuf]
    mov     esi, O_WRONLY | O_CREAT | O_TRUNC
    mov     edx, 0644
    mov     eax, SYS_open
    syscall
    test    rax, rax
    js      .err_code
    mov     r13d, eax
.copy_loop:
    mov     edi, r12d
    lea     rsi, [copybuf]
    mov     edx, 65536
    xor     eax, eax
    syscall
    test    rax, rax
    jle     .copy_end
    mov     r15, rax
    mov     edi, r13d
    lea     rsi, [copybuf]
    mov     rdx, r15
    mov     eax, SYS_write
    syscall
    cmp     rax, r15
    jne     .err_code
    jmp     .copy_loop
.copy_end:
    mov     edi, r12d
    mov     eax, SYS_close
    syscall
    mov     edi, r13d
    mov     eax, SYS_close
    syscall

    ; 9) pivot_root into <root>; the old root lands on /work/.old and is
    ;    detached right away
    lea     rdi, [pathbuf]
    lea     rsi, [rootdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_work_old]
    call    str_copy
    lea     rdi, [pathbuf]
    mov     esi, 0755
    call    mk_dir

    lea     rdi, [rootdir]
    lea     rsi, [pathbuf]
    mov     eax, SYS_pivot_root
    syscall
    test    rax, rax
    js      .err_pivot

    lea     rdi, [str_slash]
    mov     eax, SYS_chdir
    syscall

    lea     rdi, [str_old]
    mov     esi, MNT_DETACH
    mov     eax, SYS_umount2
    syscall

    lea     rdi, [str_old]
    mov     eax, SYS_rmdir
    syscall

    lea     rdi, [str_work]
    mov     eax, SYS_chdir
    syscall

    ; 10) resource limits
    mov     rdi, RLIMIT_CPU
    mov     rsi, [cpu_sec]
    call    set_limit
    mov     rdi, RLIMIT_AS
    mov     rsi, [mem_mb]
    shl     rsi, 20
    call    set_limit
    mov     rdi, RLIMIT_FSIZE
    mov     rsi, [fsize_mb]
    shl     rsi, 20
    call    set_limit
    mov     rdi, RLIMIT_NOFILE
    mov     esi, 64
    call    set_limit
    mov     rdi, RLIMIT_NPROC
    mov     esi, 128
    call    set_limit
    mov     rdi, RLIMIT_STACK
    mov     esi, 16777216
    call    set_limit
    mov     rdi, RLIMIT_CORE
    xor     esi, esi
    call    set_limit

    ; 11) no_new_privs + seccomp filter
    mov     edi, PR_SET_NO_NEW_PRIVS
    mov     esi, 1
    xor     edx, edx
    xor     r10d, r10d
    xor     r8d, r8d
    mov     eax, SYS_prctl
    syscall

    mov     edi, PR_SET_SECCOMP
    mov     esi, SECCOMP_MODE_FILTER
    lea     rdx, [sock_fprog]
    mov     eax, SYS_prctl
    syscall
    test    rax, rax
    js      .err_seccomp

    ; 12) exec the interpreter
    mov     rdi, [opt_interp]
    mov     rsi, [opt_iargv]
    lea     rdx, [envp]
    mov     eax, SYS_execve
    syscall

    lea     rsi, [msg_exec]
    jmp     die

.err_ns:
    lea     rsi, [msg_err_ns]
    jmp     die
.err_mount:
    lea     rsi, [msg_err_mount]
    jmp     die
.err_code:
    lea     rsi, [msg_err_code]
    jmp     die
.err_pivot:
    lea     rsi, [msg_err_pivot]
    jmp     die
.err_seccomp:
    lea     rsi, [msg_err_seccomp]
    jmp     die

; ============================================================================
; Helper routines
; ============================================================================

; rdi = decimal string -> rax
parse_u64:
    xor     eax, eax
.parse:
    movzx   ecx, byte [rdi]
    test    ecx, ecx
    jz      .done
    sub     ecx, 0x30
    cmp     ecx, 9
    ja      .done
    imul    rax, rax, 10
    add     rax, rcx
    inc     rdi
    jmp     .parse
.done:
    ret

; rdi = string -> rdx = length
str_len:
    xor     edx, edx
.loop:
    cmp     byte [rdi + rdx], 0
    je      .done
    inc     rdx
    jmp     .loop
.done:
    ret

; rdi = dst, rsi = src -> rax = end of dst (points at the NUL)
str_copy:
.loop:
    mov     al, [rsi]
    mov     [rdi], al
    test    al, al
    je      .done
    inc     rdi
    inc     rsi
    jmp     .loop
.done:
    mov     rax, rdi
    ret

; rdi = dst, rax = value -> rax = end of dst after the appended digits
u64_append:
    push    rbx
    lea     rbx, [numbuf + 31]
    mov     byte [rbx], 0
    mov     rcx, 10
.loop:
    xor     edx, edx
    div     rcx
    add     dl, 0x30
    dec     rbx
    mov     [rbx], dl
    test    rax, rax
    jne     .loop
.copy:
    mov     al, [rbx]
    mov     [rdi], al
    test    al, al
    je      .done
    inc     rbx
    inc     rdi
    jmp     .copy
.done:
    mov     rax, rdi
    pop     rbx
    ret

; rdi = fd, rsi = string
write_str:
    push    rbx
    push    r12
    mov     ebx, edi
    mov     r12, rsi
    mov     rdi, rsi
    call    str_len
    mov     rdi, rbx
    mov     rsi, r12
    mov     eax, SYS_write
    syscall
    pop     r12
    pop     rbx
    ret

; rsi = message (written to stderr, then exits with 127)
die:
    mov     edi, 2
    call    write_str
    mov     edi, 127
    mov     eax, SYS_exit_group
    syscall

; rdi = path, rsi = contents (string) -> rax = bytes written / negative errno
write_file_value:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    mov     rdi, rbx
    mov     esi, O_WRONLY
    xor     edx, edx
    mov     eax, SYS_open
    syscall
    test    rax, rax
    js      .done
    mov     r8d, eax
    mov     rdi, r12
    call    str_len
    mov     rdi, r8
    mov     rsi, r12
    mov     eax, SYS_write
    syscall
    mov     r9, rax                 ; keep the write() result
    mov     rdi, r8
    mov     eax, SYS_close
    syscall
    mov     rax, r9
.done:
    pop     r12
    pop     rbx
    ret

; rdi = path, esi = mode
mk_dir:
    mov     eax, SYS_mkdir
    syscall
    ret

; rsi = suffix -> rax = pathbuf (rootdir + suffix)
path_of:
    push    rsi
    lea     rdi, [pathbuf]
    lea     rsi, [rootdir]
    call    str_copy
    mov     rdi, rax
    pop     rsi
    call    str_copy
    lea     rax, [pathbuf]
    ret

; rdi = resource, rsi = value (soft limit == hard limit)
set_limit:
    mov     [rlim], rsi
    mov     [rlim + 8], rsi
    lea     rsi, [rlim]
    mov     eax, SYS_setrlimit
    syscall
    ret

; write uid_map / gid_map (only after a new user namespace was created)
; -> rax = 0 on success / 1 on failure
setup_id_map:
    lea     rdi, [str_setgroups]
    lea     rsi, [str_deny]
    call    write_file_value

    lea     rdi, [mapbuf]
    lea     rsi, [str_zero_space]
    call    str_copy
    mov     rdi, rax
    mov     rax, [host_uid]
    call    u64_append
    mov     rdi, rax
    lea     rsi, [str_space_one]
    call    str_copy
    lea     rdi, [str_uid_map]
    lea     rsi, [mapbuf]
    call    write_file_value
    test    rax, rax
    js      .bad

    lea     rdi, [mapbuf]
    lea     rsi, [str_zero_space]
    call    str_copy
    mov     rdi, rax
    mov     rax, [host_gid]
    call    u64_append
    mov     rdi, rax
    lea     rsi, [str_space_one]
    call    str_copy
    lea     rdi, [str_gid_map]
    lea     rsi, [mapbuf]
    call    write_file_value
    test    rax, rax
    js      .bad

    xor     eax, eax
    ret
.bad:
    mov     eax, 1
    ret

; cgroup v2 limits; give up on the first failure (rlimit still applies)
setup_cgroup:
    lea     rdi, [cgdir]
    mov     esi, 0755
    mov     eax, SYS_mkdir
    syscall
    test    rax, rax
    js      .ret

    ; memory.max
    lea     rdi, [memval]
    mov     rax, [mem_mb]
    shl     rax, 20
    call    u64_append

    lea     rdi, [cgfile]
    lea     rsi, [cgdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_mem_max]
    call    str_copy
    lea     rdi, [cgfile]
    lea     rsi, [memval]
    call    write_file_value

    ; pids.max
    lea     rdi, [cgfile]
    lea     rsi, [cgdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_pids_max]
    call    str_copy
    lea     rdi, [cgfile]
    lea     rsi, [str_pids_val]
    call    write_file_value

    ; cpu.max
    lea     rdi, [cgfile]
    lea     rsi, [cgdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_cpu_max]
    call    str_copy
    lea     rdi, [cgfile]
    lea     rsi, [str_cpu_val]
    call    write_file_value

    ; put ourselves into the new cgroup; the child inherits it
    lea     rdi, [cgfile]
    lea     rsi, [cgdir]
    call    str_copy
    mov     rdi, rax
    lea     rsi, [str_cg_procs]
    call    str_copy
    lea     rdi, [pidval]
    mov     rax, [host_pid]
    call    u64_append
    lea     rdi, [cgfile]
    lea     rsi, [pidval]
    call    write_file_value
.ret:
    ret

; ============================================================================
; seccomp-bpf filter
;
; Semantics:
;   arch != x86_64            -> KILL_PROCESS
;   deny-listed syscall       -> EPERM
;   clone with CLONE_NEWUSER  -> EPERM
;   socket(domain != AF_UNIX) -> EACCES   (every network request is dropped)
;   anything else             -> ALLOW
; ============================================================================
%define BPF_LD_ABS   0x20
%define BPF_JEQ_K    0x15
%define BPF_JSET_K   0x45
%define BPF_RET_K    0x06
%define RET_KILL     0x80000000
%define RET_EPERM    0x00050001
%define RET_EACCES   0x0005000D
%define RET_ALLOW    0x7fff0000

%macro FILTER_STMT 2
    dw  %1
    db  0
    db  0
    dd  %2
%endmacro

%macro FILTER_JUMP 4
    dw  %1
    db  %2
    db  %3
    dd  %4
%endmacro

section .rodata
align 8
bpf_prog:
    FILTER_STMT BPF_LD_ABS, 4                       ; 0  A = arch
    FILTER_JUMP BPF_JEQ_K, 1, 0, 0xC000003E         ; 1  x86_64 -> 3
    FILTER_STMT BPF_RET_K, RET_KILL                 ; 2
    FILTER_STMT BPF_LD_ABS, 0                       ; 3  A = nr

    FILTER_JUMP BPF_JEQ_K, 0, 1, 101                ; 4  ptrace
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 5
    FILTER_JUMP BPF_JEQ_K, 0, 1, 310                ; 6  process_vm_readv
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 7
    FILTER_JUMP BPF_JEQ_K, 0, 1, 311                ; 8  process_vm_writev
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 9
    FILTER_JUMP BPF_JEQ_K, 0, 1, 272                ; 10 unshare
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 11
    FILTER_JUMP BPF_JEQ_K, 0, 1, 308                ; 12 setns
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 13
    FILTER_JUMP BPF_JEQ_K, 0, 1, 165                ; 14 mount
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 15
    FILTER_JUMP BPF_JEQ_K, 0, 1, 166                ; 16 umount2
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 17
    FILTER_JUMP BPF_JEQ_K, 0, 1, 155                ; 18 pivot_root
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 19
    FILTER_JUMP BPF_JEQ_K, 0, 1, 161                ; 20 chroot
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 21
    FILTER_JUMP BPF_JEQ_K, 0, 1, 169                ; 22 reboot
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 23
    FILTER_JUMP BPF_JEQ_K, 0, 1, 246                ; 24 kexec_load
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 25
    FILTER_JUMP BPF_JEQ_K, 0, 1, 175                ; 26 init_module
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 27
    FILTER_JUMP BPF_JEQ_K, 0, 1, 313                ; 28 finit_module
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 29
    FILTER_JUMP BPF_JEQ_K, 0, 1, 321                ; 30 bpf
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 31
    FILTER_JUMP BPF_JEQ_K, 0, 1, 323                ; 32 userfaultfd
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 33
    FILTER_JUMP BPF_JEQ_K, 0, 1, 298                ; 34 perf_event_open
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 35
    FILTER_JUMP BPF_JEQ_K, 0, 1, 248                ; 36 add_key
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 37
    FILTER_JUMP BPF_JEQ_K, 0, 1, 250                ; 38 keyctl
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 39
    FILTER_JUMP BPF_JEQ_K, 0, 1, 425                ; 40 io_uring_setup
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 41
    FILTER_JUMP BPF_JEQ_K, 0, 1, 426                ; 42 io_uring_enter
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 43
    FILTER_JUMP BPF_JEQ_K, 0, 1, 427                ; 44 io_uring_register
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 45

    FILTER_JUMP BPF_JEQ_K, 0, 4, 56                 ; 46 clone: skip to 51 otherwise
    FILTER_STMT BPF_LD_ABS, 16                      ; 47 A = args[0] (flags)
    FILTER_JUMP BPF_JSET_K, 0, 1, CLONE_NEWUSER     ; 48 NEWUSER set -> 49
    FILTER_STMT BPF_RET_K, RET_EPERM                ; 49
    FILTER_STMT BPF_LD_ABS, 0                       ; 50 A = nr (restore)
    FILTER_JUMP BPF_JEQ_K, 0, 3, 41                 ; 51 socket: skip to 55 otherwise
    FILTER_STMT BPF_LD_ABS, 16                      ; 52 A = args[0] (domain)
    FILTER_JUMP BPF_JEQ_K, 1, 0, 1                  ; 53 AF_UNIX -> 55 (allow)
    FILTER_STMT BPF_RET_K, RET_EACCES               ; 54
    FILTER_STMT BPF_RET_K, RET_ALLOW                ; 55
bpf_prog_end:

align 8
sock_fprog:
    dw  (bpf_prog_end - bpf_prog) / 8       ; u16 len
    times 6 db 0                            ; pad up to offset 8
    dq  bpf_prog                            ; filter pointer

; ---------------------------------------------------------------- strings
str_slash:          db "/", 0
str_dev:            db "/dev", 0
str_proc:           db "/proc", 0
str_tmp:            db "/tmp", 0
str_work:           db "/work", 0
str_old:            db "/work/.old", 0
str_work_old:       db "/work/.old", 0
str_procfs:         db "proc", 0
str_tmpfs:          db "tmpfs", 0
str_tmp_opts:       db "size=16m,mode=1777", 0
str_work_opts:      db "size=32m,mode=0755", 0
str_work_main:      db "/work/main.", 0

str_root_prefix:    db "/tmp/.dwoj-root-", 0
str_cg_prefix:      db "/sys/fs/cgroup/dwoj-", 0
str_cg_root_procs:  db "/sys/fs/cgroup/cgroup.procs", 0

str_setgroups:      db "/proc/self/setgroups", 0
str_uid_map:        db "/proc/self/uid_map", 0
str_gid_map:        db "/proc/self/gid_map", 0
str_deny:           db "deny", 0
str_zero_space:     db "0 ", 0
str_space_one:      db " 1", 0

str_mem_max:        db "/memory.max", 0
str_pids_max:       db "/pids.max", 0
str_cpu_max:        db "/cpu.max", 0
str_cg_procs:       db "/cgroup.procs", 0
str_pids_val:       db "64", 0
str_cpu_val:        db "100000 100000", 0

str_bin:            db "/bin", 0
str_sbin:           db "/sbin", 0
str_lib:            db "/lib", 0
str_lib64:          db "/lib64", 0
str_lib32:          db "/lib32", 0
str_libx32:         db "/libx32", 0
str_usr:            db "/usr", 0
str_etc:            db "/etc", 0
str_var:            db "/var", 0
str_opt:            db "/opt", 0
str_home:           db "/home", 0
str_rootdir_link:   db "/root", 0
str_run:            db "/run", 0
str_srv:            db "/srv", 0
str_mnt:            db "/mnt", 0
str_media:          db "/media", 0
str_boot:           db "/boot", 0

e_path:             db "PATH=/usr/local/bin:/usr/bin:/bin", 0
e_home:             db "HOME=/work", 0
e_tmp:              db "TMPDIR=/tmp", 0
e_lang:             db "LANG=C.UTF-8", 0
e_lc:               db "LC_ALL=C.UTF-8", 0
e_pyio:             db "PYTHONIOENCODING=utf-8", 0
e_pydont:           db "PYTHONDONTWRITEBYTECODE=1", 0

msg_usage:      db "dwoj-sandbox: 用法 <cpu秒> <内存MB> <文件MB> <扩展名> <代码路径> <解释器> [参数...]", 10, 0
msg_err_userns: db "dwoj-sandbox: 无法创建用户命名空间（检查 kernel.unprivileged_userns_clone）", 10, 0
msg_err_uidmap: db "dwoj-sandbox: 无法写入 uid_map/gid_map（Ubuntu 24.04+ 默认禁止非特权用户命名空间）。请以 root 运行，或执行 sysctl -w kernel.apparmor_restrict_unprivileged_userns=0", 10, 0
msg_err_ns:     db "dwoj-sandbox: 无法创建命名空间", 10, 0
msg_err_fork:   db "dwoj-sandbox: fork 失败", 10, 0
msg_err_mount:  db "dwoj-sandbox: 挂载 rootfs 失败", 10, 0
msg_err_code:   db "dwoj-sandbox: 拷贝被测代码失败", 10, 0
msg_err_pivot:  db "dwoj-sandbox: pivot_root 失败", 10, 0
msg_err_seccomp: db "dwoj-sandbox: 安装 seccomp 过滤器失败", 10, 0
msg_exec:       db "dwoj-sandbox: execve 失败", 10, 0

; ============================================================================
section .data
align 8
cpu_sec:    dq 0
mem_mb:     dq 0
fsize_mb:   dq 0
host_pid:   dq 0
host_uid:   dq 0
host_gid:   dq 0
opt_ext:    dq 0
opt_code:   dq 0
opt_interp: dq 0
opt_iargv:  dq 0

bind_table:
    dq str_usr, str_bin, str_sbin, str_lib, str_lib64, str_lib32, str_libx32
    dq str_etc, str_var, str_opt, str_home, str_rootdir_link, str_run
    dq str_srv, str_mnt, str_media, str_boot, str_dev, 0

cleanup_table:
    dq str_usr, str_bin, str_sbin, str_lib, str_lib64, str_lib32, str_libx32
    dq str_etc, str_var, str_opt, str_home, str_rootdir_link, str_run
    dq str_srv, str_mnt, str_media, str_boot, str_dev
    dq str_proc, str_tmp, str_work, 0

envp:
    dq e_path, e_home, e_tmp, e_lang, e_lc, e_pyio, e_pydont, 0

; ============================================================================
section .bss
align 16
rootdir:        resb 128
cgdir:          resb 128
cgfile:         resb 192
pathbuf:        resb 192
mapbuf:         resb 64
memval:         resb 32
pidval:         resb 32
numbuf:         resb 32
copybuf:        resb 65536
wait_status:    resd 1
alignb 8
rlim:           resq 2
