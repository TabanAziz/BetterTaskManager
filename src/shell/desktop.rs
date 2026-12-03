//! Ask the Windows desktop to launch the file manager with its own user token.

use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::ptr::null_mut;

use windows::core::{Interface, BSTR};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, IDispatch, IServiceProvider, CLSCTX_DISABLE_AAA,
    CLSCTX_LOCAL_SERVER, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Shell::{
    IShellBrowser, IShellDispatch2, IShellFolderViewDual, IShellWindows, SID_STopLevelBrowser, ShellWindows,
    SVGIO_BACKGROUND, SWC_DESKTOP, SWFO_NEEDDISPATCH,
};
use windows_sys::Win32::Foundation::HWND;
use windows_sys::Win32::Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY};
use windows_sys::Win32::System::Registry::{RegCloseKey, RegOpenUserClassesRoot, KEY_READ};
use windows_sys::Win32::System::Threading::{OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::WindowsAndMessaging::{GetShellWindow, GetWindowThreadProcessId, SW_SHOWNORMAL};

struct Apartment;

impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { CoUninitialize() };
    }
}

fn window_process(window: HWND) -> Option<u32> {
    let mut pid = 0;
    unsafe { GetWindowThreadProcessId(window, &mut pid) };
    (pid != 0).then_some(pid)
}

fn desktop_token(pid: u32) -> Option<OwnedHandle> {
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        let process = OwnedHandle::from_raw_handle(process);
        let mut token = null_mut();
        if OpenProcessToken(process.as_raw_handle(), TOKEN_QUERY, &mut token) == 0 {
            return None;
        }
        let token = OwnedHandle::from_raw_handle(token);
        let mut elevation = TOKEN_ELEVATION { TokenIsElevated: 0 };
        let mut size = 0;
        let read = GetTokenInformation(
            token.as_raw_handle(),
            TokenElevation,
            std::ptr::from_mut(&mut elevation).cast(),
            std::mem::size_of_val(&elevation) as u32,
            &mut size,
        );
        (read != 0 && elevation.TokenIsElevated == 0).then_some(token)
    }
}

fn desktop_explorer(token: &OwnedHandle) -> Option<String> {
    unsafe {
        let mut classes = null_mut();
        if RegOpenUserClassesRoot(token.as_raw_handle(), 0, KEY_READ, &mut classes) != 0 {
            return None;
        }
        let exe = super::registered_explorer(classes, r"Directory\shell");
        RegCloseKey(classes);
        exe
    }
}

fn selection_arguments(path: &str) -> String {
    // Double any backslashes immediately before the closing Windows argument quote.
    let trailing = path.len() - path.trim_end_matches('\\').len();
    format!(r#"--select "{path}{}""#, "\\".repeat(trailing))
}

unsafe fn desktop_shell(pid: u32) -> Option<IShellDispatch2> {
    let windows: IShellWindows =
        CoCreateInstance(&ShellWindows, None, CLSCTX_LOCAL_SERVER | CLSCTX_DISABLE_AAA).ok()?;
    let empty = VARIANT::default();
    let mut hwnd = 0;
    let desktop = windows.FindWindowSW(&empty, &empty, SWC_DESKTOP, &mut hwnd, SWFO_NEEDDISPATCH).ok()?;
    if window_process(hwnd as isize as HWND)? != pid {
        return None;
    }
    let provider: IServiceProvider = desktop.cast().ok()?;
    let browser: IShellBrowser = provider.QueryService(&SID_STopLevelBrowser).ok()?;
    let view = browser.QueryActiveShellView().ok()?;
    let background: IDispatch = view.GetItemObject(SVGIO_BACKGROUND).ok()?;
    let folder: IShellFolderViewDual = background.cast().ok()?;
    folder.Application().ok()?.cast().ok()
}

pub(super) fn show_in_better_explorer(path: &str) -> Option<()> {
    unsafe {
        let pid = window_process(GetShellWindow())?;
        let token = desktop_token(pid)?;
        let exe = desktop_explorer(&token)?;

        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok().ok()?;
        let _apartment = Apartment;
        desktop_shell(pid)?
            .ShellExecute(
                &BSTR::from(exe),
                &VARIANT::from(selection_arguments(path).as_str()),
                &VARIANT::default(),
                &VARIANT::from("open"),
                &VARIANT::from(SW_SHOWNORMAL),
            )
            .ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selection_quotes_paths_with_spaces_and_trailing_backslashes() {
        assert_eq!(selection_arguments(r"C:\My Files\Aufgabe ü.txt"), r#"--select "C:\My Files\Aufgabe ü.txt""#);
        assert_eq!(selection_arguments(r"C:\"), r#"--select "C:\\""#);
        assert_eq!(selection_arguments(r"\\server\share\My Files\\"), r#"--select "\\server\share\My Files\\\\""#);
    }

    #[test]
    #[ignore = "requires an interactive desktop running Windows Explorer"]
    fn live_desktop_shell_can_read_the_interactive_users_folder_registration() {
        let pid = window_process(unsafe { GetShellWindow() }).expect("desktop window");
        let token = desktop_token(pid).expect("unelevated desktop token");
        if !super::super::elevated() {
            let current = super::super::registered_explorer(
                windows_sys::Win32::System::Registry::HKEY_CURRENT_USER,
                r"Software\Classes\Directory\shell",
            );
            assert_eq!(desktop_explorer(&token), current);
        }
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok().expect("COM apartment");
            let _apartment = Apartment;
            assert!(desktop_shell(pid).is_some(), "Explorer's desktop must supply the shell automation object");
        }
    }
}
