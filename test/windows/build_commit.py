"""Builds the ghostty.exe of another commit on Windows and prints its path.

    python test/windows/build_commit.py <commit>
    python test/windows/resize.py <the path that it printed>

The commit is anything that git takes, such as a hash, a branch, or HEAD~3. It
is built in a temporary worktree, so the working tree stays as it is. The bin and
share folders of the result stay in .zig-cache/commit-builds, and the same commit
is not built again. Only the path goes to stdout. Only the standard library is
needed. The exit code is not 0 if there is no path.
"""

import argparse
import ctypes as c
import msvcrt
import os
import shutil
import subprocess
import sys
from ctypes import wintypes as w

JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000
JobObjectExtendedLimitInformation = 9

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
BUILDS = os.path.join(ROOT, ".zig-cache", "commit-builds")
# Short, because the paths of the dependencies in it are long
WORKTREE = os.path.join(BUILDS, "w")


def git(*args, stdout=subprocess.PIPE):
    return subprocess.run(["git", "-C", ROOT, *args], check=True,
                          stdout=stdout, encoding="utf-8").stdout


def kill_children_on_exit():
    """Otherwise a build could outlive this process and hold files in the worktree."""
    kernel32 = c.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateJobObjectW.restype = w.HANDLE
    kernel32.GetCurrentProcess.restype = w.HANDLE
    kernel32.SetInformationJobObject.argtypes = [w.HANDLE, c.c_int, c.c_void_p, w.DWORD]
    kernel32.AssignProcessToJobObject.argtypes = [w.HANDLE, w.HANDLE]
    job = kernel32.CreateJobObjectW(None, None)
    limits = (c.c_uint64 * 18)()  # JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    limits[2] = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    # The handle of the job stays open until this process exits.
    if not (kernel32.SetInformationJobObject(
                job, JobObjectExtendedLimitInformation, limits, c.sizeof(limits))
            and kernel32.AssignProcessToJobObject(job, kernel32.GetCurrentProcess())):
        raise c.WinError(c.get_last_error())


def remove_worktree():
    """Also removes one that a stopped run left behind."""
    if os.path.exists(WORKTREE):
        # A dependency has a file named "._.", which only a \\?\ path can delete
        shutil.rmtree("\\\\?\\" + WORKTREE)
    for line in git("worktree", "list", "--porcelain").splitlines():
        key, _, path = line.partition(" ")
        if key == "worktree" and os.path.normcase(path) == os.path.normcase(WORKTREE):
            # Forced twice, because a stopped `worktree add` leaves it locked
            git("worktree", "remove", "--force", "--force", WORKTREE, stdout=sys.stderr)


def build(commit, result):
    remove_worktree()
    try:
        git("worktree", "add", "--detach", WORKTREE, commit, stdout=sys.stderr)
        subprocess.run(["zig", "build", "-Dapp-runtime=win32"],
                       cwd=WORKTREE, check=True, stdout=sys.stderr)
        out = os.path.join(WORKTREE, "zig-out")
        if not os.path.isfile(os.path.join(out, "bin", "ghostty.exe")):
            sys.exit("build_commit.py: the build made no ghostty.exe")
        for name in set(os.listdir(out)) - {"bin", "share"}:
            path = os.path.join(out, name)
            shutil.rmtree(path) if os.path.isdir(path) else os.remove(path)
        os.rename(out, result)  # at once, so that the folder is never half there
    finally:
        remove_worktree()


def main():
    parser = argparse.ArgumentParser(description="Builds the ghostty.exe of a commit.")
    parser.add_argument("commit")
    name = parser.parse_args().commit
    try:
        commit = git("rev-parse", "--verify", "--end-of-options", name + "^{commit}").strip()
    except subprocess.CalledProcessError:
        sys.exit(f"build_commit.py: no commit {name}")

    result = os.path.join(BUILDS, commit)
    exe = os.path.join(result, "bin", "ghostty.exe")
    if not os.path.isfile(exe):
        os.makedirs(BUILDS, exist_ok=True)
        with open(os.path.join(BUILDS, "lock"), "w") as lock:
            try:
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError:
                sys.exit("build_commit.py: another run is building, try again later")
            if not os.path.isfile(exe):  # the other run may have just finished
                kill_children_on_exit()
                build(commit, result)
    print(exe)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:  # its own message is above
        sys.exit(f"build_commit.py: {error.cmd[0]} failed with exit code {error.returncode}")
    except OSError as error:
        sys.exit(f"build_commit.py: {error}")
