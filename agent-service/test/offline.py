"""A process without a network, on Linux."""
import ctypes
import errno
import platform


def offline():
    """Deny socket and connect syscalls in this process and its descendants."""
    machine = platform.machine()
    numbers = {'x86_64': (41, 42), 'aarch64': (198, 203)}[machine]
    class Filter(ctypes.Structure):
        _fields_ = [('code', ctypes.c_ushort), ('jt', ctypes.c_ubyte),
                    ('jf', ctypes.c_ubyte), ('k', ctypes.c_uint)]
    class Program(ctypes.Structure):
        _fields_ = [('length', ctypes.c_ushort), ('filter', ctypes.POINTER(Filter))]
    code = (Filter * 6)(Filter(0x20, 0, 0, 0), Filter(0x15, 2, 0, numbers[0]),
                        Filter(0x15, 1, 0, numbers[1]), Filter(0x06, 0, 0, 0x7fff0000),
                        Filter(0x06, 0, 0, 0x00050000 | errno.EPERM),
                        Filter(0x06, 0, 0, 0x7fff0000))
    program = Program(len(code), code)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(38, 1, 0, 0, 0) or libc.prctl(22, 2, ctypes.byref(program)):
        raise OSError(ctypes.get_errno(), 'seccomp setup failed')
