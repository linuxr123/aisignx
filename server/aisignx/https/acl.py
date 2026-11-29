"""Who may read a private key file (server.key, ca.key) in the TLS folder.

The key must stay readable by the account the server runs as (LOCAL SERVICE on an install made by
install-server.ps1, a service user on Linux) and by nginx, also when an administrator or root writes it
(`flask https self-signed`, `import`, `use-ca`, setup-nginx). Everybody else must not read it.

Windows: when the TLS folder is already private (no ACE that a new file inherits gives Everyone, Users,
Authenticated Users or a similar group any access), the key keeps the access list it inherits from the
folder: install-server.ps1 set that up for exactly the right accounts. Otherwise inheritance is removed
and only these accounts are granted: this process's account, SYSTEM, Administrators, the folder's owner,
LOCAL SERVICE (the server's account on an install) and any other single account the folder hands its files.

Linux: mode 0600. When root writes it into a folder owned by another user (the service user), the file
is given to that user, so the server can still read it.

Best effort: False when it could not be done; the caller logs a warning.
"""
from __future__ import annotations

import os
from pathlib import Path

SYSTEM, ADMINS, LOCAL_SERVICE = "S-1-5-18", "S-1-5-32-544", "S-1-5-19"
# Groups that stand for "many people": a folder that hands its files to one of them is not private.
BROAD_SIDS = frozenset({
    "S-1-1-0",        # Everyone
    "S-1-2-0",        # LOCAL
    "S-1-5-4",        # INTERACTIVE
    "S-1-5-7",        # ANONYMOUS LOGON
    "S-1-5-11",       # Authenticated Users
    "S-1-5-14",       # Remote Interactive Logon
    "S-1-5-32-545",   # Users
    "S-1-5-32-546",   # Guests
    "S-1-5-32-547",   # Power Users
    "S-1-15-2-1",     # ALL APPLICATION PACKAGES
    "S-1-15-2-2",     # ALL RESTRICTED APPLICATION PACKAGES
})
CREATOR_OWNER, OWNER_RIGHTS = "S-1-3-0", "S-1-3-4"   # stand-ins, not accounts: the file's own owner is granted
_OBJECT_INHERIT, _INHERIT_ONLY = 0x01, 0x08


def own_sid() -> str | None:
    """The SID of the account this process runs as (Windows), e.g. S-1-5-19 for LOCAL SERVICE."""
    import ctypes
    from ctypes import wintypes

    advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    advapi32.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    advapi32.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD,
                                             ctypes.POINTER(wintypes.DWORD)]
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    token = wintypes.HANDLE()
    if not advapi32.OpenProcessToken(kernel32.GetCurrentProcess(), 0x0008, ctypes.byref(token)):  # TOKEN_QUERY
        return None
    try:
        size = wintypes.DWORD()
        advapi32.GetTokenInformation(token, 1, None, 0, ctypes.byref(size))  # 1 = TokenUser
        buf = ctypes.create_string_buffer(size.value)
        if not advapi32.GetTokenInformation(token, 1, buf, size, ctypes.byref(size)):
            return None
        return _sid_text(ctypes.cast(buf, ctypes.POINTER(ctypes.c_void_p))[0])  # TOKEN_USER starts with the SID
    finally:
        kernel32.CloseHandle(token)


def _sid_text(psid) -> str | None:
    import ctypes
    from ctypes import wintypes

    advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    advapi32.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.LPWSTR)]
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    text = wintypes.LPWSTR()
    if not advapi32.ConvertSidToStringSidW(psid, ctypes.byref(text)):
        return None
    try:
        return text.value
    finally:
        kernel32.LocalFree(text)


def folder_access(folder: Path) -> tuple[str | None, list[str]] | None:
    """(owner SID, SIDs that a new file in `folder` inherits an allow ACE for), or None when it cannot be read."""
    import ctypes
    from ctypes import wintypes

    advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    advapi32.GetNamedSecurityInfoW.argtypes = [wintypes.LPCWSTR, ctypes.c_int, wintypes.DWORD,
                                               ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
                                               ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
                                               ctypes.POINTER(ctypes.c_void_p)]
    advapi32.GetNamedSecurityInfoW.restype = wintypes.DWORD
    advapi32.GetAce.argtypes = [ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p)]
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]

    class AclHeader(ctypes.Structure):
        _fields_ = [("rev", ctypes.c_ubyte), ("sbz1", ctypes.c_ubyte), ("size", ctypes.c_ushort),
                    ("count", ctypes.c_ushort), ("sbz2", ctypes.c_ushort)]

    class AceHeader(ctypes.Structure):
        _fields_ = [("type", ctypes.c_ubyte), ("flags", ctypes.c_ubyte), ("size", ctypes.c_ushort),
                    ("mask", wintypes.DWORD)]

    owner, dacl, sd = ctypes.c_void_p(), ctypes.c_void_p(), ctypes.c_void_p()
    # SE_FILE_OBJECT = 1; OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION = 0x1 | 0x4
    if advapi32.GetNamedSecurityInfoW(str(folder), 1, 0x5, ctypes.byref(owner), None, ctypes.byref(dacl), None,
                                      ctypes.byref(sd)) != 0:
        return None
    try:
        sids: list[str] = []
        if dacl.value:
            for i in range(ctypes.cast(dacl, ctypes.POINTER(AclHeader)).contents.count):
                ace = ctypes.c_void_p()
                if not advapi32.GetAce(dacl, i, ctypes.byref(ace)):
                    return None
                head = ctypes.cast(ace, ctypes.POINTER(AceHeader)).contents
                if head.type != 0 or not head.flags & _OBJECT_INHERIT or not head.mask:  # 0 = ACCESS_ALLOWED_ACE
                    continue
                sid = _sid_text(ace.value + ctypes.sizeof(AceHeader))
                if sid and sid not in sids:
                    sids.append(sid)
        else:
            sids.append("S-1-1-0")      # a NULL DACL lets everyone in
        return (_sid_text(owner) if owner.value else None), sids
    finally:
        kernel32.LocalFree(sd)


def plan(own: str | None, access: tuple[str | None, list[str]] | None) -> list[str] | None:
    """The accounts to grant on the key file, or None to keep what it inherits from a private folder."""
    if access is not None and not any(s in BROAD_SIDS for s in access[1]):
        return None
    owner, inherited = access or (None, [])
    keep = [s for s in inherited if s not in BROAD_SIDS and s not in (CREATOR_OWNER, OWNER_RIGHTS)]
    return list(dict.fromkeys(s for s in (own, SYSTEM, ADMINS, owner, LOCAL_SERVICE, *keep) if s and s not in BROAD_SIDS))


def restrict(path: Path) -> bool:
    """Make the private key file at `path` readable only by the accounts that should read it (module docstring)."""
    if os.name != "nt":
        return _restrict_posix(path)
    import subprocess

    grants = plan(own_sid(), folder_access(path.parent))
    if grants is None:
        return True       # the folder is private: the file keeps the access list it inherits
    icacls = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "icacls.exe"
    if not icacls.is_file():
        return False
    try:
        done = subprocess.run([str(icacls), str(path), "/inheritance:r", "/grant:r", *(f"*{s}:F" for s in grants)],
                              capture_output=True, timeout=20, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def _restrict_posix(path: Path) -> bool:
    try:
        os.chmod(path, 0o600)
        if hasattr(os, "geteuid") and os.geteuid() == 0:
            st = os.stat(path.parent)
            if st.st_uid != 0:       # root writing into the service user's folder: the file is that user's
                os.chown(path, st.st_uid, st.st_gid)
        return True
    except OSError:
        return False
