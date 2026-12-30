const std = @import("std");
const windows = std.os.windows;

// NOTE: The Windows part of the Zig stdlib is currently in the process of
// having most of its features removed, with the ultimate goal of switching to
// serve as a support for higher-level functionality offered in places like
// `std.Io` only. As such this file serves as a "bridge" between type
// information (mostly coming from stdlib) and manually-defined constants and
// external functions.

// Utility functions
pub const GetCurrentProcess = windows.GetCurrentProcess;
pub const GetCurrentProcessId = windows.GetCurrentProcessId;
pub const GetLastError = windows.GetLastError;
pub const unexpectedError = windows.unexpectedError;
pub const unexpectedStatus = windows.unexpectedStatus;

// Primitive types
pub const ATOM = windows.ATOM;
pub const BOOL = windows.BOOL;
pub const COORD = windows.COORD;
pub const DWORD = windows.DWORD;
pub const DWORD_PTR = windows.DWORD_PTR;
pub const HANDLE = windows.HANDLE;
pub const HBRUSH = windows.HBRUSH;
pub const HCURSOR = windows.HCURSOR;
pub const HDC = windows.HDC;
pub const HICON = windows.HICON;
pub const HIMC = *align(1) const anyopaque;
pub const HINSTANCE = windows.HINSTANCE;
pub const HKL = *align(1) const anyopaque;
pub const HMONITOR = *align(1) const anyopaque;
pub const HPCON = windows.LPVOID;
pub const HRESULT = c_long;
pub const HKEY = *opaque {};
pub const HWND = windows.HWND;
pub const LARGE_INTEGER = windows.LARGE_INTEGER;
pub const LPARAM = isize;
pub const LPCWSTR = windows.LPCWSTR;
pub const LPSTR = windows.LPSTR;
pub const LPVOID = windows.LPVOID;
pub const LPWSTR = windows.LPWSTR;
pub const LRESULT = isize;
pub const PVOID = windows.PVOID;
pub const SIZE_T = windows.SIZE_T;
pub const UINT = windows.UINT;
pub const ULONG = windows.ULONG;
pub const ULONG_PTR = windows.ULONG_PTR;
pub const UNICODE_STRING = windows.UNICODE_STRING;
pub const Win32Error = windows.Win32Error;
pub const WPARAM = usize;

// Structs and opaque types
pub const LPPROC_THREAD_ATTRIBUTE_LIST = ?*anyopaque;
pub const SECURITY_ATTRIBUTES = windows.SECURITY_ATTRIBUTES;
pub const STARTF_USESTDHANDLES = windows.STARTF_USESTDHANDLES;
pub const STARTUPINFOW = windows.STARTUPINFOW;

pub const OVERLAPPED = extern struct {
    Internal: ULONG_PTR,
    InternalHigh: ULONG_PTR,
    DUMMYUNIONNAME: extern union {
        DUMMYSTRUCTNAME: extern struct {
            Offset: DWORD,
            OffsetHigh: DWORD,
        },
        Pointer: ?PVOID,
    },
    hEvent: ?HANDLE,
};
pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: DWORD,
    dwThreadId: DWORD,
};
pub const STARTUPINFOEX = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST,
};
pub const POINT = extern struct {
    x: c_long,
    y: c_long,
};
pub const RECT = extern struct {
    left: c_long,
    top: c_long,
    right: c_long,
    bottom: c_long,
};
pub const CANDIDATEFORM = extern struct {
    dwIndex: DWORD,
    dwStyle: DWORD,
    ptCurrentPos: POINT,
    rcArea: RECT,
};
pub const COMPOSITIONFORM = extern struct {
    dwStyle: DWORD,
    ptCurrentPos: POINT,
    rcArea: RECT,
};
pub const MSG = extern struct {
    hwnd: ?HWND,
    message: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    time: DWORD,
    pt: POINT,
};
pub const SHELLEXECUTEINFOW = extern struct {
    cbSize: DWORD = @sizeOf(SHELLEXECUTEINFOW),
    fMask: ULONG = 0,
    hwnd: ?HWND = null,
    lpVerb: ?LPCWSTR = null,
    lpFile: ?LPCWSTR = null,
    lpParameters: ?LPCWSTR = null,
    lpDirectory: ?LPCWSTR = null,
    nShow: c_int = 0,
    hInstApp: ?HINSTANCE = null,
    lpIDList: ?*anyopaque = null,
    lpClass: ?LPCWSTR = null,
    hkeyClass: ?*anyopaque = null,
    dwHotKey: DWORD = 0,
    /// A union with hMonitor
    hIcon: ?HANDLE = null,
    hProcess: ?HANDLE = null,

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(SHELLEXECUTEINFOW) == 112);
    }
};
pub const TASKDIALOG_BUTTON = extern struct {
    nButtonID: c_int align(1),
    pszButtonText: LPCWSTR align(1),
};
pub const TASKDIALOGCALLBACK = *const fn (HWND, UINT, WPARAM, LPARAM, isize) callconv(.winapi) HRESULT;
/// The header packs this to a byte, unlike most of Win32.
pub const TASKDIALOGCONFIG = extern struct {
    cbSize: UINT align(1) = @sizeOf(TASKDIALOGCONFIG),
    hwndParent: ?HWND align(1) = null,
    hInstance: ?HINSTANCE align(1) = null,
    dwFlags: DWORD align(1) = 0,
    dwCommonButtons: DWORD align(1) = 0,
    pszWindowTitle: ?LPCWSTR align(1) = null,
    pszMainIcon: ?RESOURCE align(1) = null,
    pszMainInstruction: ?LPCWSTR align(1) = null,
    pszContent: ?LPCWSTR align(1) = null,
    cButtons: UINT align(1) = 0,
    pButtons: ?[*]align(1) const TASKDIALOG_BUTTON align(1) = null,
    nDefaultButton: c_int align(1) = 0,
    cRadioButtons: UINT align(1) = 0,
    pRadioButtons: ?[*]align(1) const TASKDIALOG_BUTTON align(1) = null,
    nDefaultRadioButton: c_int align(1) = 0,
    pszVerificationText: ?LPCWSTR align(1) = null,
    pszExpandedInformation: ?LPCWSTR align(1) = null,
    pszExpandedControlText: ?LPCWSTR align(1) = null,
    pszCollapsedControlText: ?LPCWSTR align(1) = null,
    pszFooterIcon: ?RESOURCE align(1) = null,
    pszFooter: ?LPCWSTR align(1) = null,
    pfCallback: ?TASKDIALOGCALLBACK align(1) = null,
    lpCallbackData: isize align(1) = 0,
    cxWidth: UINT align(1) = 0,

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(TASKDIALOGCONFIG) == 160);
    }
};
pub const TRACKMOUSEEVENT = extern struct {
    cbSize: DWORD = @sizeOf(TRACKMOUSEEVENT),
    dwFlags: DWORD,
    hwndTrack: HWND,
    dwHoverTime: DWORD = 0,
};
pub const MONITORINFO = extern struct {
    cbSize: DWORD,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: DWORD,
};
pub const WINDOWPLACEMENT = extern struct {
    length: UINT,
    flags: UINT,
    showCmd: UINT,
    ptMinPosition: POINT,
    ptMaxPosition: POINT,
    rcNormalPosition: RECT,
};
pub const WNDPROC = *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub const WNDCLASSEXW = extern struct {
    cbSize: UINT = @sizeOf(WNDCLASSEXW),
    style: UINT,
    lpfnWndProc: WNDPROC,
    cbClsExtra: c_int = 0,
    cbWndExtra: c_int = 0,
    hInstance: ?HINSTANCE,
    hIcon: ?HICON,
    hCursor: ?HCURSOR,
    hbrBackground: ?HBRUSH,
    lpszMenuName: ?LPCWSTR = null,
    lpszClassName: LPCWSTR,
    hIconSm: ?HICON = null,
};
pub const PIXELFORMATDESCRIPTOR = extern struct {
    nSize: u16 = @sizeOf(PIXELFORMATDESCRIPTOR),
    nVersion: u16 = 1,
    dwFlags: DWORD = 0,
    iPixelType: u8 = 0,
    cColorBits: u8 = 0,
    cRedBits: u8 = 0,
    cRedShift: u8 = 0,
    cGreenBits: u8 = 0,
    cGreenShift: u8 = 0,
    cBlueBits: u8 = 0,
    cBlueShift: u8 = 0,
    cAlphaBits: u8 = 0,
    cAlphaShift: u8 = 0,
    cAccumBits: u8 = 0,
    cAccumRedBits: u8 = 0,
    cAccumGreenBits: u8 = 0,
    cAccumBlueBits: u8 = 0,
    cAccumAlphaBits: u8 = 0,
    cDepthBits: u8 = 0,
    cStencilBits: u8 = 0,
    cAuxBuffers: u8 = 0,
    iLayerType: u8 = 0,
    bReserved: u8 = 0,
    dwLayerMask: DWORD = 0,
    dwVisibleMask: DWORD = 0,
    dwDamageMask: DWORD = 0,
};
/// The name or the integer ID of a resource, like the values from
/// MAKEINTRESOURCEW. An ID isn't necessarily aligned like a string.
pub const RESOURCE = *align(1) const anyopaque;

// Well-known constant values
pub const HTCLIENT = 1;
pub const HWND_MESSAGE: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
pub const IDC_APPSTARTING: RESOURCE = @ptrFromInt(32650);
pub const IDC_ARROW: RESOURCE = @ptrFromInt(32512);
pub const IDC_CROSS: RESOURCE = @ptrFromInt(32515);
pub const IDC_HAND: RESOURCE = @ptrFromInt(32649);
pub const IDC_HELP: RESOURCE = @ptrFromInt(32651);
pub const IDC_IBEAM: RESOURCE = @ptrFromInt(32513);
pub const IDC_NO: RESOURCE = @ptrFromInt(32648);
pub const IDC_SIZEALL: RESOURCE = @ptrFromInt(32646);
pub const IDC_SIZENESW: RESOURCE = @ptrFromInt(32643);
pub const IDC_SIZENS: RESOURCE = @ptrFromInt(32645);
pub const IDC_SIZENWSE: RESOURCE = @ptrFromInt(32642);
pub const IDC_SIZEWE: RESOURCE = @ptrFromInt(32644);
pub const IDC_WAIT: RESOURCE = @ptrFromInt(32514);
pub const IDCANCEL = 2;
pub const IDOK = 1;
pub const INFINITE = 4294967295;
pub const INVALID_HANDLE_VALUE = windows.INVALID_HANDLE_VALUE;
pub const MAX_PATH = windows.MAX_PATH;
pub const FALSE: windows.BOOL = .fromBool(false);
pub const TRUE: windows.BOOL = .fromBool(true);

// Bit-field and enum constant values
pub const ATTACH_PARENT_PROCESS: DWORD = 0xFFFFFFFF;
pub const CFS_EXCLUDE = 0x0080;
pub const CFS_POINT = 0x0002;
pub const CF_UNICODETEXT = 13;
pub const COINIT_APARTMENTTHREADED = 0x2;
pub const COINIT_DISABLE_OLE1DDE = 0x4;
pub const CPS_COMPLETE = 0x0001;
pub const CREATE_UNICODE_ENVIRONMENT = 0x00000400;
pub const CS_OWNDC = 0x0020;
pub const CW_USEDEFAULT: c_int = std.math.minInt(c_int);
pub const DELETE = 0x00010000;
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

/// Not documented. Windows 10 uses this from 1809 to 1909.
pub const DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 = 19;
pub const ERROR_SUCCESS = 0;
pub const EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0xFFFF_FFFF_8000_0001);
pub const FILE_ATTRIBUTE_NORMAL = 0x80;
pub const FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000;
pub const FILE_FLAG_OVERLAPPED = 0x40000000;
/// GetFinalPathNameByHandleW dwFlags: normalized name with a DOS drive
/// letter (both are the zero flag values).
pub const FILE_NAME_NORMALIZED = 0x0;
pub const FILE_NON_DIRECTORY_FILE = 0x00000040;
/// NtCreateFile CreateDisposition: open an existing file, never create.
/// Distinct from the Win32 CreateFileW value OPEN_EXISTING.
pub const FILE_OPEN = 0x00000001;
pub const FILE_OPEN_REPARSE_POINT = 0x00200000;
pub const FILE_SHARE_DELETE = 0x00000004;
pub const FILE_SHARE_READ = 0x00000001;
pub const FILE_SHARE_WRITE = 0x00000002;
pub const FILE_SYNCHRONOUS_IO_NONALERT = 0x00000020;
pub const GCS_COMPSTR = 0x0008;
pub const GCS_RESULTSTR = 0x0800;
pub const GENERIC_READ = 0x80000000;
pub const GENERIC_WRITE = 0x40000000;
pub const GMEM_MOVEABLE = 0x0002;
pub const GWLP_USERDATA = -21;
pub const GWL_STYLE = -16;
pub const HANDLE_FLAG_INHERIT = 0x00000001;
pub const ISC_SHOWUICOMPOSITIONWINDOW = 0x80000000;
pub const MAPVK_VK_TO_VSC_EX = 4;
pub const MEM_COMMIT = 0x1000;
pub const MEM_RELEASE = 0x8000;
pub const MEM_RESERVE = 0x2000;
pub const MNC_CLOSE = 1;
pub const MONITOR_DEFAULTTONEAREST = 0x00000002;
pub const NI_COMPOSITIONSTR = 0x0015;
pub const OPEN_EXISTING = 3; // Known as FILE_OPEN in Windows docs
pub const PAGE_READWRITE = 0x04;
pub const PFD_DOUBLEBUFFER = 0x00000001;
pub const PFD_DRAW_TO_WINDOW = 0x00000004;
pub const PFD_SUPPORT_OPENGL = 0x00000020;
pub const PFD_TYPE_RGBA = 0;
pub const PIPE_ACCESS_INBOUND = 0x00000001;
pub const PIPE_ACCESS_OUTBOUND = 0x00000002;
pub const PIPE_TYPE_BYTE = 0x00000000;
pub const PM_NOREMOVE = 0x0000;
pub const PM_REMOVE = 0x0001;
pub const PROC_THREAD_ATTRIBUTE_ADDITIVE = 0x00040000;
pub const PROC_THREAD_ATTRIBUTE_INPUT = 0x00020000;
pub const PROC_THREAD_ATTRIBUTE_NUMBER = 0x0000FFFF;
pub const PROC_THREAD_ATTRIBUTE_THREAD = 0x00010000;
pub const QS_SENDMESSAGE = 0x0040;
pub const STD_ERROR_HANDLE: DWORD = @bitCast(@as(i32, -12));
pub const STD_INPUT_HANDLE: DWORD = @bitCast(@as(i32, -10));
pub const STD_OUTPUT_HANDLE: DWORD = @bitCast(@as(i32, -11));
pub const RRF_RT_REG_DWORD = 0x10;
pub const S_OK = 0;
pub const SEE_MASK_NOASYNC = 0x00000100;
pub const SIZE_MAXIMIZED = 2;
pub const SIZE_MINIMIZED = 1;
pub const SIZE_RESTORED = 0;
pub const SWP_FRAMECHANGED = 0x0020;
pub const SWP_NOACTIVATE = 0x0010;
pub const SWP_NOMOVE = 0x0002;
pub const SWP_NOOWNERZORDER = 0x0200;
pub const SWP_NOSIZE = 0x0001;
pub const SWP_NOZORDER = 0x0004;
pub const SW_RESTORE = 9;
pub const SW_SHOWDEFAULT = 10;
pub const SW_SHOWMAXIMIZED = 3;
pub const SW_SHOWNORMAL = 1;
pub const SYNCHRONIZE = 0x00100000;
pub const TDF_ALLOW_DIALOG_CANCELLATION = 0x0008;
pub const TDF_POSITION_RELATIVE_TO_WINDOW = 0x1000;
pub const TDF_SIZE_TO_CONTENT = 0x01000000;
pub const TDM_CLICK_BUTTON = 0x0466;
pub const TDN_CREATED = 0;
pub const TME_LEAVE = 0x00000002;
/// ToUnicodeEx wFlags: don't change the state of the keyboard, such as a
/// pending dead key.
pub const TOUNICODE_KEEP_STATE = 0x4;
pub const VK_CAPITAL = 0x14;
pub const VK_CLEAR = 0x0C;
pub const VK_CONTROL = 0x11;
pub const VK_DELETE = 0x2E;
pub const VK_DOWN = 0x28;
pub const VK_END = 0x23;
pub const VK_ESCAPE = 0x1B;
pub const VK_F4 = 0x73;
pub const VK_HANGUL = 0x15;
pub const VK_HANJA = 0x19;
pub const VK_HOME = 0x24;
pub const VK_INSERT = 0x2D;
pub const VK_LCONTROL = 0xA2;
pub const VK_LEFT = 0x25;
pub const VK_LMENU = 0xA4;
pub const VK_LSHIFT = 0xA0;
pub const VK_LWIN = 0x5B;
pub const VK_NEXT = 0x22;
pub const VK_NUMLOCK = 0x90;
pub const VK_PACKET = 0xE7;
pub const VK_PRIOR = 0x21;
pub const VK_PROCESSKEY = 0xE5;
pub const VK_RCONTROL = 0xA3;
pub const VK_RIGHT = 0x27;
pub const VK_RMENU = 0xA5;
pub const VK_RSHIFT = 0xA1;
pub const VK_RWIN = 0x5C;
pub const VK_SPACE = 0x20;
pub const VK_UP = 0x26;
pub const VOLUME_NAME_DOS = 0x0;
pub const WAIT_FAILED = 0xFFFFFFFF;
pub const WAIT_OBJECT_0 = 0;
pub const WHEEL_DELTA = 120;
pub const WM_APP = 0x8000;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_CHAR = 0x0102;
pub const WM_CLOSE = 0x0010;
pub const WM_DEADCHAR = 0x0103;
pub const WM_DESTROY = 0x0002;
pub const WM_DPICHANGED = 0x02E0;
pub const WM_IME_COMPOSITION = 0x010F;
pub const WM_IME_ENDCOMPOSITION = 0x010E;
pub const WM_IME_SETCONTEXT = 0x0281;
pub const WM_IME_STARTCOMPOSITION = 0x010D;
pub const WM_INPUTLANGCHANGE = 0x0051;
pub const WM_KEYDOWN = 0x0100;
pub const WM_KEYFIRST = 0x0100;
pub const WM_KEYLAST = 0x0109;
pub const WM_KEYUP = 0x0101;
pub const WM_KILLFOCUS = 0x0008;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_MBUTTONDOWN = 0x0207;
pub const WM_MBUTTONUP = 0x0208;
pub const WM_MENUCHAR = 0x0120;
pub const WM_MOUSEHWHEEL = 0x020E;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_PAINT = 0x000F;
pub const WM_RBUTTONDOWN = 0x0204;
pub const WM_RBUTTONUP = 0x0205;
pub const WM_SETCURSOR = 0x0020;
pub const WM_SETFOCUS = 0x0007;
pub const WM_SETTINGCHANGE = 0x001A;
pub const WM_SIZE = 0x0005;
pub const WM_SYSCHAR = 0x0106;
pub const WM_SYSDEADCHAR = 0x0107;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_SYSKEYUP = 0x0105;
pub const WM_TIMER = 0x0113;
pub const WM_XBUTTONDOWN = 0x020B;
pub const WM_XBUTTONUP = 0x020C;
pub const WS_OVERLAPPED = 0x00000000;
pub const WS_OVERLAPPEDWINDOW = 0x00CF0000;
pub const XBUTTON1 = 1;
pub const XBUTTON2 = 2;

/// IOCTL that fills the output buffer with bytes from the kernel CSPRNG
/// behind `\Device\CNG` (what ProcessPrng and BCryptGenRandom draw from).
pub const IOCTL_KSEC_GEN_RANDOM: CTL_CODE = windows.IOCTL.KSEC.GEN_RANDOM;

/// Makes the console host ask for keys in win32-input-mode (mode 9001). This
/// is from the source of Windows Terminal and not in the Windows SDK. Hosts
/// from before June 2020 ignore it, and current ones ask regardless.
pub const PSEUDOCONSOLE_WIN32_INPUT_MODE: DWORD = 0x4;

pub const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = ProcThreadAttributeValue(
    .ProcThreadAttributePseudoConsole,
    false,
    true,
    false,
);

// Types needed for ntdll calls
pub const ACCESS_MASK = windows.ACCESS_MASK;
pub const CTL_CODE = windows.CTL_CODE;
pub const FILE_ALL_INFORMATION = windows.FILE.ALL_INFORMATION;
pub const FILE_ATTRIBUTE_TAG_INFORMATION = windows.FILE.ATTRIBUTE_TAG_INFO;
pub const FILE_DISPOSITION_INFORMATION = windows.FILE.DISPOSITION.INFORMATION;
pub const FILE_DISPOSITION_INFORMATION_EX = windows.FILE.DISPOSITION.INFORMATION.EX;
pub const FILE_INFORMATION_CLASS = windows.FILE.INFORMATION_CLASS;
pub const FILE_POSITION_INFORMATION = windows.FILE.POSITION_INFORMATION;
pub const FILE_STANDARD_INFORMATION = windows.FILE.STANDARD_INFORMATION;
pub const IO_STATUS_BLOCK = windows.IO_STATUS_BLOCK;
pub const NTSTATUS = windows.NTSTATUS;
pub const OBJECT_ATTRIBUTES = windows.OBJECT.ATTRIBUTES;

// Exported functions by library
pub const exp = struct {
    pub const kernel32 = struct {
        pub extern "kernel32" fn CreatePipe(
            hReadPipe: *HANDLE,
            hWritePipe: *HANDLE,
            lpPipeAttributes: ?*const SECURITY_ATTRIBUTES,
            nSize: DWORD,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn CreatePseudoConsole(
            size: COORD,
            hInput: HANDLE,
            hOutput: HANDLE,
            dwFlags: DWORD,
            phPC: *HPCON,
        ) callconv(.winapi) HRESULT;
        pub extern "kernel32" fn ResizePseudoConsole(
            hPC: HPCON,
            size: COORD,
        ) callconv(.winapi) HRESULT;
        pub extern "kernel32" fn ClosePseudoConsole(hPC: HPCON) callconv(.winapi) void;
        pub extern "kernel32" fn InitializeProcThreadAttributeList(
            lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST,
            dwAttributeCount: DWORD,
            dwFlags: DWORD,
            lpSize: *SIZE_T,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn UpdateProcThreadAttribute(
            lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST,
            dwFlags: DWORD,
            Attribute: DWORD_PTR,
            lpValue: PVOID,
            cbSize: SIZE_T,
            lpPreviousValue: ?PVOID,
            lpReturnSize: ?*SIZE_T,
        ) callconv(.winapi) BOOL;
        // Duplicated here because lpCommandLine is not marked optional in zig std
        pub extern "kernel32" fn CreateProcessW(
            lpApplicationName: ?LPWSTR,
            lpCommandLine: ?LPWSTR,
            lpProcessAttributes: ?*SECURITY_ATTRIBUTES,
            lpThreadAttributes: ?*SECURITY_ATTRIBUTES,
            bInheritHandles: BOOL,
            dwCreationFlags: DWORD,
            lpEnvironment: ?*anyopaque,
            lpCurrentDirectory: ?LPWSTR,
            lpStartupInfo: *STARTUPINFOW,
            lpProcessInformation: *PROCESS_INFORMATION,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-getcomputernamea
        pub extern "kernel32" fn GetComputerNameA(
            lpBuffer: LPSTR,
            nSize: *DWORD,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-gettemppathw
        pub extern "kernel32" fn GetTempPathW(
            nBufferLength: DWORD,
            lpBuffer: LPWSTR,
        ) callconv(.winapi) DWORD;
        pub extern "kernel32" fn SetHandleInformation(
            hObject: HANDLE,
            dwMask: DWORD,
            dwFlags: DWORD,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn CreateFileW(
            lpFileName: LPCWSTR,
            dwDesiredAccess: DWORD,
            dwShareMode: DWORD,
            lpSecurityAttributes: ?*SECURITY_ATTRIBUTES,
            dwCreationDisposition: DWORD,
            dwFlagsAndAttributes: DWORD,
            hTemplateFile: ?HANDLE,
        ) callconv(.winapi) HANDLE;
        pub extern "kernel32" fn GetFileAttributesW(
            lpFileName: LPCWSTR,
        ) callconv(.winapi) DWORD;
        pub extern "kernel32" fn CreateNamedPipeW(
            lpName: LPCWSTR,
            dwOpenMode: DWORD,
            dwPipeMode: DWORD,
            nMaxInstances: DWORD,
            nOutBufferSize: DWORD,
            nInBufferSize: DWORD,
            nDefaultTimeOut: DWORD,
            lpSecurityAttributes: ?*const SECURITY_ATTRIBUTES,
        ) callconv(.winapi) HANDLE;
        pub extern "kernel32" fn CloseHandle(
            hObject: HANDLE,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn VirtualAlloc(
            lpAddress: ?LPVOID,
            dwSize: SIZE_T,
            flAllocationType: DWORD,
            flProtect: DWORD,
        ) callconv(.winapi) ?LPVOID;
        pub extern "kernel32" fn VirtualFree(
            lpAddress: ?LPVOID,
            dwSize: SIZE_T,
            dwFreeType: DWORD,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/memoryapi/nf-memoryapi-discardvirtualmemory
        pub extern "kernel32" fn DiscardVirtualMemory(
            VirtualAddress: PVOID,
            Size: SIZE_T,
        ) callconv(.winapi) DWORD;
        pub extern "kernel32" fn WaitForSingleObject(
            hHandle: HANDLE,
            dwMilliseconds: DWORD,
        ) callconv(.winapi) DWORD;
        /// https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-waitformultipleobjects
        pub extern "kernel32" fn WaitForMultipleObjects(
            nCount: DWORD,
            lpHandles: [*]const HANDLE,
            bWaitAll: BOOL,
            dwMilliseconds: DWORD,
        ) callconv(.winapi) DWORD;
        /// https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-createeventw
        pub extern "kernel32" fn CreateEventW(
            lpEventAttributes: ?*SECURITY_ATTRIBUTES,
            bManualReset: BOOL,
            bInitialState: BOOL,
            lpName: ?LPCWSTR,
        ) callconv(.winapi) ?HANDLE;
        /// https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-setevent
        pub extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
        pub extern "kernel32" fn GetExitCodeProcess(
            hProcess: HANDLE,
            lpExitCode: *DWORD,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getprocesshandlecount
        pub extern "kernel32" fn GetProcessHandleCount(
            hProcess: HANDLE,
            pdwHandleCount: *DWORD,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn TerminateProcess(
            hProcess: HANDLE,
            uExitCode: UINT,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn CancelIoEx(
            hFile: HANDLE,
            lpOverlapped: ?*OVERLAPPED,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/ioapiset/nf-ioapiset-getoverlappedresult
        pub extern "kernel32" fn GetOverlappedResult(
            hFile: HANDLE,
            lpOverlapped: *OVERLAPPED,
            lpNumberOfBytesTransferred: *DWORD,
            bWait: BOOL,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn ReadFile(
            hFile: HANDLE,
            lpBuffer: LPVOID,
            nNumberOfBytesToRead: DWORD,
            lpNumberOfBytesRead: ?*DWORD,
            lpOverlapped: ?*OVERLAPPED,
        ) callconv(.winapi) BOOL;
        /// https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-getfinalpathnamebyhandlew
        pub extern "kernel32" fn GetFinalPathNameByHandleW(
            hFile: HANDLE,
            lpszFilePath: [*]u16,
            cchFilePath: DWORD,
            dwFlags: DWORD,
        ) callconv(.winapi) DWORD;
        pub extern "kernel32" fn GetModuleHandleW(
            lpModuleName: ?LPCWSTR,
        ) callconv(.winapi) ?HINSTANCE;
        pub extern "kernel32" fn GlobalAlloc(uFlags: UINT, dwBytes: SIZE_T) callconv(.winapi) ?HANDLE;
        pub extern "kernel32" fn GlobalFree(hMem: HANDLE) callconv(.winapi) ?HANDLE;
        pub extern "kernel32" fn GlobalLock(hMem: HANDLE) callconv(.winapi) ?LPVOID;
        pub extern "kernel32" fn GlobalUnlock(hMem: HANDLE) callconv(.winapi) BOOL;
        pub extern "kernel32" fn GlobalSize(hMem: HANDLE) callconv(.winapi) SIZE_T;
        pub extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) ?HANDLE;
        pub extern "kernel32" fn SetStdHandle(
            nStdHandle: DWORD,
            hHandle: ?HANDLE,
        ) callconv(.winapi) BOOL;
        pub extern "kernel32" fn AttachConsole(dwProcessId: DWORD) callconv(.winapi) BOOL;
        pub extern "kernel32" fn OutputDebugStringW(lpOutputString: LPCWSTR) callconv(.winapi) void;
    };
    pub const user32 = struct {
        pub extern "user32" fn RegisterClassExW(
            lpwcx: *const WNDCLASSEXW,
        ) callconv(.winapi) ATOM;
        pub extern "user32" fn CreateWindowExW(
            dwExStyle: DWORD,
            lpClassName: LPCWSTR,
            lpWindowName: LPCWSTR,
            dwStyle: DWORD,
            x: c_int,
            y: c_int,
            nWidth: c_int,
            nHeight: c_int,
            hWndParent: ?HWND,
            hMenu: ?*anyopaque,
            hInstance: ?HINSTANCE,
            lpParam: ?*anyopaque,
        ) callconv(.winapi) ?HWND;
        pub extern "user32" fn DestroyWindow(hWnd: HWND) callconv(.winapi) BOOL;
        pub extern "user32" fn ShowWindow(hWnd: HWND, nCmdShow: c_int) callconv(.winapi) BOOL;
        pub extern "user32" fn SetWindowTextW(hWnd: HWND, lpString: LPCWSTR) callconv(.winapi) BOOL;
        pub extern "user32" fn IsIconic(hWnd: HWND) callconv(.winapi) BOOL;
        pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
        pub extern "user32" fn DefWindowProcW(
            hWnd: HWND,
            Msg: UINT,
            wParam: WPARAM,
            lParam: LPARAM,
        ) callconv(.winapi) LRESULT;
        // Only exported by 64-bit Windows.
        pub extern "user32" fn GetWindowLongPtrW(hWnd: HWND, nIndex: c_int) callconv(.winapi) isize;
        pub extern "user32" fn SetWindowLongPtrW(
            hWnd: HWND,
            nIndex: c_int,
            dwNewLong: isize,
        ) callconv(.winapi) isize;
        pub extern "user32" fn GetMessageW(
            lpMsg: *MSG,
            hWnd: ?HWND,
            wMsgFilterMin: UINT,
            wMsgFilterMax: UINT,
        ) callconv(.winapi) c_int;
        pub extern "user32" fn PeekMessageW(
            lpMsg: *MSG,
            hWnd: ?HWND,
            wMsgFilterMin: UINT,
            wMsgFilterMax: UINT,
            wRemoveMsg: UINT,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn TranslateMessage(lpMsg: *const MSG) callconv(.winapi) BOOL;
        pub extern "user32" fn DispatchMessageW(lpMsg: *const MSG) callconv(.winapi) LRESULT;
        pub extern "user32" fn PostMessageW(
            hWnd: ?HWND,
            Msg: UINT,
            wParam: WPARAM,
            lParam: LPARAM,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn PostQuitMessage(nExitCode: c_int) callconv(.winapi) void;
        pub extern "user32" fn MsgWaitForMultipleObjects(
            nCount: DWORD,
            pHandles: [*]const HANDLE,
            fWaitAll: BOOL,
            dwMilliseconds: DWORD,
            dwWakeMask: DWORD,
        ) callconv(.winapi) DWORD;
        pub extern "user32" fn GetWindowRect(hWnd: HWND, lpRect: *RECT) callconv(.winapi) BOOL;
        pub extern "user32" fn GetClientRect(hWnd: HWND, lpRect: *RECT) callconv(.winapi) BOOL;
        pub extern "user32" fn ValidateRect(hWnd: HWND, lpRect: ?*const RECT) callconv(.winapi) BOOL;
        pub extern "user32" fn GetDpiForWindow(hwnd: HWND) callconv(.winapi) UINT;
        pub extern "user32" fn ScreenToClient(hWnd: HWND, lpPoint: *POINT) callconv(.winapi) BOOL;
        pub extern "user32" fn SetCapture(hWnd: HWND) callconv(.winapi) ?HWND;
        pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
        pub extern "user32" fn TrackMouseEvent(lpEventTrack: *TRACKMOUSEEVENT) callconv(.winapi) BOOL;
        pub extern "user32" fn GetKeyState(nVirtKey: c_int) callconv(.winapi) c_short;
        pub extern "user32" fn GetKeyboardState(lpKeyState: *[256]u8) callconv(.winapi) BOOL;
        pub extern "user32" fn GetKeyboardLayout(idThread: DWORD) callconv(.winapi) ?HKL;
        pub extern "user32" fn MapVirtualKeyExW(
            uCode: UINT,
            uMapType: UINT,
            dwhkl: ?HKL,
        ) callconv(.winapi) UINT;
        pub extern "user32" fn ToUnicodeEx(
            wVirtKey: UINT,
            wScanCode: UINT,
            lpKeyState: *const [256]u8,
            pwszBuff: [*]u16,
            cchBuff: c_int,
            wFlags: UINT,
            dwhkl: ?HKL,
        ) callconv(.winapi) c_int;
        pub extern "user32" fn SetTimer(
            hWnd: ?HWND,
            nIDEvent: usize,
            uElapse: UINT,
            lpTimerFunc: ?*const anyopaque,
        ) callconv(.winapi) usize;
        pub extern "user32" fn KillTimer(hWnd: ?HWND, uIDEvent: usize) callconv(.winapi) BOOL;
        pub extern "user32" fn GetWindowPlacement(
            hWnd: HWND,
            lpwndpl: *WINDOWPLACEMENT,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn SetWindowPlacement(
            hWnd: HWND,
            lpwndpl: *const WINDOWPLACEMENT,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn SetWindowPos(
            hWnd: HWND,
            hWndInsertAfter: ?HWND,
            X: c_int,
            Y: c_int,
            cx: c_int,
            cy: c_int,
            uFlags: UINT,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn MonitorFromWindow(
            hwnd: HWND,
            dwFlags: DWORD,
        ) callconv(.winapi) ?HMONITOR;
        pub extern "user32" fn GetMonitorInfoW(
            hMonitor: HMONITOR,
            lpmi: *MONITORINFO,
        ) callconv(.winapi) BOOL;
        pub extern "user32" fn OpenClipboard(hWndNewOwner: ?HWND) callconv(.winapi) BOOL;
        pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
        pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
        pub extern "user32" fn IsClipboardFormatAvailable(format: UINT) callconv(.winapi) BOOL;
        pub extern "user32" fn GetClipboardData(uFormat: UINT) callconv(.winapi) ?HANDLE;
        pub extern "user32" fn SetClipboardData(uFormat: UINT, hMem: ?HANDLE) callconv(.winapi) ?HANDLE;
        pub extern "user32" fn RegisterClipboardFormatW(lpszFormat: LPCWSTR) callconv(.winapi) UINT;
        pub extern "user32" fn GetDC(hWnd: ?HWND) callconv(.winapi) ?HDC;
        pub extern "user32" fn ReleaseDC(hWnd: ?HWND, hDC: HDC) callconv(.winapi) c_int;
        pub extern "user32" fn LoadCursorW(
            hInstance: ?HINSTANCE,
            lpCursorName: RESOURCE,
        ) callconv(.winapi) ?HCURSOR;
        pub extern "user32" fn SetCursor(hCursor: ?HCURSOR) callconv(.winapi) ?HCURSOR;
        pub extern "user32" fn LoadIconW(
            hInstance: ?HINSTANCE,
            lpIconName: RESOURCE,
        ) callconv(.winapi) ?HICON;
    };
    pub const gdi32 = struct {
        pub extern "gdi32" fn ChoosePixelFormat(
            hdc: HDC,
            ppfd: *const PIXELFORMATDESCRIPTOR,
        ) callconv(.winapi) c_int;
        pub extern "gdi32" fn DescribePixelFormat(
            hdc: HDC,
            iPixelFormat: c_int,
            nBytes: UINT,
            ppfd: *PIXELFORMATDESCRIPTOR,
        ) callconv(.winapi) c_int;
        pub extern "gdi32" fn SetPixelFormat(
            hdc: HDC,
            format: c_int,
            ppfd: *const PIXELFORMATDESCRIPTOR,
        ) callconv(.winapi) BOOL;
        pub extern "gdi32" fn SwapBuffers(hdc: HDC) callconv(.winapi) BOOL;
    };
    pub const imm32 = struct {
        pub extern "imm32" fn ImmGetContext(hWnd: HWND) callconv(.winapi) ?HIMC;
        pub extern "imm32" fn ImmReleaseContext(hWnd: HWND, hIMC: HIMC) callconv(.winapi) BOOL;
        pub extern "imm32" fn ImmGetCompositionStringW(
            hIMC: HIMC,
            dwIndex: DWORD,
            lpBuf: ?*anyopaque,
            dwBufLen: DWORD,
        ) callconv(.winapi) c_long;
        pub extern "imm32" fn ImmNotifyIME(
            hIMC: HIMC,
            dwAction: DWORD,
            dwIndex: DWORD,
            dwValue: DWORD,
        ) callconv(.winapi) BOOL;
        pub extern "imm32" fn ImmSetCandidateWindow(
            hIMC: HIMC,
            lpCandidate: *const CANDIDATEFORM,
        ) callconv(.winapi) BOOL;
        pub extern "imm32" fn ImmSetCompositionWindow(
            hIMC: HIMC,
            lpCompForm: *const COMPOSITIONFORM,
        ) callconv(.winapi) BOOL;
    };
    pub const comctl32 = struct {
        pub extern "comctl32" fn TaskDialogIndirect(
            pTaskConfig: *const TASKDIALOGCONFIG,
            pnButton: ?*c_int,
            pnRadioButton: ?*c_int,
            pfVerificationFlagChecked: ?*BOOL,
        ) callconv(.winapi) HRESULT;
    };
    pub const ole32 = struct {
        pub extern "ole32" fn CoInitializeEx(
            pvReserved: ?LPVOID,
            dwCoInit: DWORD,
        ) callconv(.winapi) HRESULT;
        pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
    };
    pub const shell32 = struct {
        pub extern "shell32" fn ShellExecuteExW(
            pExecInfo: *SHELLEXECUTEINFOW,
        ) callconv(.winapi) BOOL;
    };
    pub const advapi32 = struct {
        pub extern "advapi32" fn RegGetValueW(
            hkey: HKEY,
            lpSubKey: ?LPCWSTR,
            lpValue: ?LPCWSTR,
            dwFlags: DWORD,
            pdwType: ?*DWORD,
            pvData: ?*anyopaque,
            pcbData: ?*DWORD,
        ) callconv(.winapi) c_long;
    };
    pub const dwmapi = struct {
        pub extern "dwmapi" fn DwmFlush() callconv(.winapi) HRESULT;
        pub extern "dwmapi" fn DwmSetWindowAttribute(
            hwnd: HWND,
            dwAttribute: DWORD,
            pvAttribute: *const anyopaque,
            cbAttribute: DWORD,
        ) callconv(.winapi) HRESULT;
    };
    pub const ntdll = struct {
        pub extern "ntdll" fn NtCreateFile(
            FileHandle: *HANDLE,
            DesiredAccess: ACCESS_MASK,
            ObjectAttributes: *OBJECT_ATTRIBUTES,
            IoStatusBlock: *IO_STATUS_BLOCK,
            AllocationSize: ?*LARGE_INTEGER,
            FileAttributes: ULONG,
            ShareAccess: ULONG,
            CreateDisposition: ULONG,
            CreateOptions: ULONG,
            EaBuffer: ?*anyopaque,
            EaLength: ULONG,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtOpenFile(
            FileHandle: *HANDLE,
            DesiredAccess: ACCESS_MASK,
            ObjectAttributes: *OBJECT_ATTRIBUTES,
            IoStatusBlock: *IO_STATUS_BLOCK,
            ShareAccess: ULONG,
            OpenOptions: ULONG,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtClose(Handle: HANDLE) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtReadFile(
            FileHandle: HANDLE,
            Event: ?HANDLE,
            ApcRoutine: ?*const anyopaque,
            ApcContext: ?*anyopaque,
            IoStatusBlock: *IO_STATUS_BLOCK,
            Buffer: *anyopaque,
            Length: ULONG,
            ByteOffset: ?*const LARGE_INTEGER,
            Key: ?*const ULONG,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtQueryInformationFile(
            FileHandle: HANDLE,
            IoStatusBlock: *IO_STATUS_BLOCK,
            FileInformation: *anyopaque,
            Length: ULONG,
            FileInformationClass: FILE_INFORMATION_CLASS,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtSetInformationFile(
            FileHandle: HANDLE,
            IoStatusBlock: *IO_STATUS_BLOCK,
            FileInformation: *anyopaque,
            Length: ULONG,
            FileInformationClass: FILE_INFORMATION_CLASS,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn NtDeviceIoControlFile(
            FileHandle: HANDLE,
            Event: ?HANDLE,
            ApcRoutine: ?*const anyopaque,
            ApcContext: ?*anyopaque,
            IoStatusBlock: *IO_STATUS_BLOCK,
            IoControlCode: CTL_CODE,
            InputBuffer: ?*const anyopaque,
            InputBufferLength: ULONG,
            OutputBuffer: ?*anyopaque,
            OutputBufferLength: ULONG,
        ) callconv(.winapi) NTSTATUS;
        /// Resolves a Win32 path against the process working directory and
        /// canonicalizes it, keeping any `\\?\` or `\\.\` prefix. Returns
        /// the byte length written excluding the terminator, the required
        /// byte length if the buffer is too small, or 0 on failure.
        pub extern "ntdll" fn RtlGetFullPathName_U(
            FileName: [*:0]const u16,
            BufferByteLength: ULONG,
            Buffer: [*]u16,
            ShortName: ?*[*:0]const u16,
        ) callconv(.winapi) ULONG;
        /// The futex primitives that kernel32's WaitOnAddress and
        /// WakeByAddress* forward to. Timeout is a relative (negative)
        /// interval in 100ns units, null to wait forever.
        pub extern "ntdll" fn RtlWaitOnAddress(
            Address: *const anyopaque,
            CompareAddress: *const anyopaque,
            AddressSize: SIZE_T,
            Timeout: ?*const LARGE_INTEGER,
        ) callconv(.winapi) NTSTATUS;
        pub extern "ntdll" fn RtlWakeAddressSingle(Address: *const anyopaque) callconv(.winapi) void;
        pub extern "ntdll" fn RtlWakeAddressAll(Address: *const anyopaque) callconv(.winapi) void;
    };
};

pub const ProcThreadAttributeNumber = enum(DWORD) {
    ProcThreadAttributePseudoConsole = 22,
    _,
};

/// Corresponds to the ProcThreadAttributeValue define in WinBase.h
pub fn ProcThreadAttributeValue(
    comptime attribute: ProcThreadAttributeNumber,
    comptime thread: bool,
    comptime input: bool,
    comptime additive: bool,
) DWORD {
    return (@backingInt(attribute) & PROC_THREAD_ATTRIBUTE_NUMBER) |
        (if (thread) PROC_THREAD_ATTRIBUTE_THREAD else 0) |
        (if (input) PROC_THREAD_ATTRIBUTE_INPUT else 0) |
        (if (additive) PROC_THREAD_ATTRIBUTE_ADDITIVE else 0);
}

/// Makes output to stdout and stderr visible to whoever ran us. A program of
/// the GUI subsystem starts without a console, so this attaches to the one of
/// the parent process. Handles that the parent redirected are kept.
pub fn attachParentConsole() void {
    const ids = [_]DWORD{ STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE };
    var saved: [ids.len]?HANDLE = undefined;
    for (&saved, ids) |*handle, id| handle.* = exp.kernel32.GetStdHandle(id);
    if (validHandle(saved[1]) and validHandle(saved[2])) return;

    // Without a console to attach to, output goes to NUL so that writing it
    // doesn't fail.
    const attached = exp.kernel32.AttachConsole(ATTACH_PARENT_PROCESS) != FALSE;
    const name = std.unicode.utf8ToUtf16LeStringLiteral;
    const device = if (attached) name("CONOUT$") else name("NUL");

    // AttachConsole replaces all three std handles with console handles, even
    // the ones that the parent redirected to a file or a pipe. So each of
    // them has to be put back.
    for (saved, ids) |handle, id| {
        // stdin stays as it was even if it is invalid: an interactive shell
        // doesn't wait for us, so we would compete with it for input.
        if (id == STD_INPUT_HANDLE or validHandle(handle)) {
            _ = exp.kernel32.SetStdHandle(id, handle);
            continue;
        }

        const output = exp.kernel32.CreateFileW(
            device,
            GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            null,
            OPEN_EXISTING,
            0,
            null,
        );
        _ = exp.kernel32.SetStdHandle(id, output);
    }
}

fn validHandle(handle: ?HANDLE) bool {
    return handle != null and handle != INVALID_HANDLE_VALUE;
}

/// The most UTF-8 bytes of one message to the debugger.
const debug_log_len = 2048;

/// Sends a line to the debugger, or to DebugView if there is none. This is
/// thread safe and doesn't allocate.
pub fn debugLog(comptime fmt: []const u8, args: anytype) void {
    var utf8: [debug_log_len]u8 = undefined;
    var utf16: [debug_log_len:0]u16 = undefined;
    exp.kernel32.OutputDebugStringW(formatDebugLog(&utf8, &utf16, fmt, args));
}

/// Formats a line for `debugLog`. It always ends in a newline. A message that
/// is too long is cut between codepoints and ends in an ellipsis. Bytes that
/// aren't UTF-8 become U+FFFD.
fn formatDebugLog(
    utf8: *[debug_log_len]u8,
    utf16: *[debug_log_len:0]u16,
    comptime fmt: []const u8,
    args: anytype,
) [:0]const u16 {
    var writer: std.Io.Writer = .fixed(utf8);
    const fits = if (writer.print(fmt ++ "\n", args)) true else |_| false;

    var len = writer.end;
    if (!fits) {
        const ellipsis = "…\n";
        len = codepointBoundary(utf8[0..len], @min(len, utf8.len - ellipsis.len));
        @memcpy(utf8[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }

    // A codepoint never takes more UTF-16 units than UTF-8 bytes, and neither
    // does a replaced byte, so this can't overflow.
    var i: usize = 0;
    var out: usize = 0;
    while (i < len) {
        var n: usize = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 0;
        const codepoint: u21 = codepoint: {
            if (n > 0 and i + n <= len) {
                if (std.unicode.utf8Decode(utf8[i..][0..n])) |v| break :codepoint v else |_| {}
            }
            n = 1;
            break :codepoint std.unicode.replacement_character;
        };
        i += n;

        if (codepoint < 0x10000) {
            utf16[out] = @intCast(codepoint);
            out += 1;
        } else {
            const high = codepoint - 0x10000;
            utf16[out] = @intCast(0xD800 + (high >> 10));
            utf16[out + 1] = @intCast(0xDC00 + (high & 0x3FF));
            out += 2;
        }
    }

    utf16[out] = 0;
    return utf16[0..out :0];
}

/// The last position up to `end` that doesn't split a codepoint of `text`.
fn codepointBoundary(text: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and end - i < 3) {
        i -= 1;
        if (text[i] & 0xC0 == 0x80) continue;
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return end;
        return if (i + n > end) i else end;
    }
    return end;
}

fn testDebugLog(message: []const u8, expected: []const u8) !void {
    var utf8: [debug_log_len]u8 = undefined;
    var utf16: [debug_log_len:0]u16 = undefined;
    const actual = formatDebugLog(&utf8, &utf16, "{s}", .{message});
    const alloc = std.testing.allocator;
    const actual_utf8 = try std.unicode.utf16LeToUtf8Alloc(alloc, actual);
    defer alloc.free(actual_utf8);
    try std.testing.expectEqualStrings(expected, actual_utf8);
}

fn repeated(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const chunks: [count][text.len]u8 = @splat(text[0..text.len].*);
    return @ptrCast(&chunks);
}

test "debug log: text ends in a newline" {
    try testDebugLog("", "\n");
    try testDebugLog("info: ghostty", "info: ghostty\n");
    try testDebugLog("한글 😀", "한글 😀\n");
}

test "debug log: invalid UTF-8 is replaced" {
    try testDebugLog("a\xffb", "a\u{FFFD}b\n");
    // A sequence that ends early, and an encoded surrogate
    try testDebugLog("\xed\x95", "\u{FFFD}\u{FFFD}\n");
    try testDebugLog("\xed\xa0\x80", "\u{FFFD}\u{FFFD}\u{FFFD}\n");
    try testDebugLog(
        repeated("\x80", 3000),
        repeated("\u{FFFD}", 2044) ++ "…\n",
    );
}

test "debug log: only a line over the limit is cut" {
    try testDebugLog(repeated("a", 2047), repeated("a", 2047) ++ "\n");
    try testDebugLog(repeated("a", 2048), repeated("a", 2044) ++ "…\n");
    try testDebugLog(repeated("a", 4000), repeated("a", 2044) ++ "…\n");
}

test "debug log: a cut doesn't split a codepoint" {
    // The cut is after 2044 bytes. Put it at each offset inside characters
    // of 2, 3, and 4 bytes, and right after them.
    inline for (.{ "é", "한", "😀" }) |char| {
        inline for (1..char.len + 1) |offset| {
            const before = repeated("a", 2044 - offset);
            const kept = if (offset == char.len) char else "";
            try testDebugLog(
                before ++ char ++ repeated("b", 100),
                before ++ kept ++ "…\n",
            );
        }
    }
}
