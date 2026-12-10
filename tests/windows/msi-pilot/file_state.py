"""Fingerprint file contents and Windows owner, group and access rules for rollback checks."""
import ctypes
import hashlib


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def security_digest(path):
    # Compare the Windows owner, group and discretionary ACL without logging identities.
    api = ctypes.WinDLL("advapi32", use_last_error=True)
    read_security = api.GetFileSecurityW
    read_security.argtypes = [ctypes.c_wchar_p, ctypes.c_uint32, ctypes.c_void_p,
                              ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32)]
    size = ctypes.c_uint32()
    read_security(str(path), 7, None, 0, ctypes.byref(size))
    if not size.value:
        raise ctypes.WinError(ctypes.get_last_error())
    buffer = ctypes.create_string_buffer(size.value)
    if not read_security(str(path), 7, buffer, len(buffer), ctypes.byref(size)):
        raise ctypes.WinError(ctypes.get_last_error())
    to_text = api.ConvertSecurityDescriptorToStringSecurityDescriptorW
    to_text.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32,
                        ctypes.POINTER(ctypes.c_wchar_p), ctypes.c_void_p]
    descriptor = ctypes.c_wchar_p()
    if not to_text(buffer, 1, 7, ctypes.byref(descriptor), None):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        return hashlib.sha256(descriptor.value.encode("utf-8")).hexdigest()
    finally:
        ctypes.windll.kernel32.LocalFree(ctypes.cast(descriptor, ctypes.c_void_p))


def snapshot(folder):
    files = {}
    security = {}
    for path in [folder, *sorted(folder.rglob("*"))]:
        name = path.relative_to(folder).as_posix()
        security[name] = security_digest(path)
        if path.is_file():
            files[name] = digest(path)
    return files, security
