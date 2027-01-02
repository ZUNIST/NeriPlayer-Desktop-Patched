//! 主窗口状态记忆：启动时恢复上次的尺寸、位置与最大化状态。
//!
//! 显示由前端挂载完成后调用 [`apply_window_state`] 触发，保证「按记录摆好位置 →
//! 最大化 → 显示」在同一次调用内完成，避免启动时先按默认尺寸露出再变大的闪烁。

use tauri::Manager as _;

/// 恢复持久化的窗口状态，并**负责把 `main` 窗口显示出来**。
///
/// 前端在 Vue 挂载完成后调用一次，调用方不要再自己 `show()`：显示与最大化
/// 必须在同一次命令内连续执行，否则会看到「先按默认尺寸露出再变大」的闪烁。
///
/// 不直接用 `restore_state`：它恢复 maximized 时仍会先按「最大化时记录的物理尺寸」
/// set_size，刚 show 的窗口 maximize 偶发不生效就会停在中间尺寸。
/// 此外，快速最大化/还原时插件会把「最大化时的物理尺寸」写成 `maximized: false`，
/// 这类脏数据必须识别出来，否则启动后窗口会停在一个异常尺寸（表现为窗口突然变小）。
#[tauri::command]
pub fn apply_window_state(window: tauri::WebviewWindow) -> Result<(), String> {
    use tauri_plugin_window_state::{StateFlags, WindowExt};
    if window.label() != "main" {
        return window
            .restore_state(StateFlags::SIZE | StateFlags::POSITION | StateFlags::MAXIMIZED)
            .map_err(|error| error.to_string());
    }
    let should_maximize = restore_main_window(&window).unwrap_or_else(|error| {
        log::warn!(target: "window", "failed to restore window state: {error}");
        false
    });
    // 窗口以 `visible: false` 创建（tauri.conf.json），显示由本命令负责。
    //
    // 显示与最大化必须在同一次调用内连续完成：之前是前端 `show()` 之后再 invoke 本命令，
    // 两次之间隔了一次 IPC 往返，窗口会先按默认尺寸露出几十到几百毫秒再变大，
    // 表现为启动时「小窗口闪一下」。
    //
    // 之所以先 maximize 再 show：Windows 的 `SW_MAXIMIZE` 会连带把隐藏窗口显示出来，
    // 最大化场景可以做到「一露面就是最大化」，完全没有中间帧；个别情况下隐藏窗口
    // maximize 不生效，所以 show 之后再补一次（对已最大化的窗口是空操作）。
    if should_maximize {
        let _ = window.maximize();
    }
    let _ = window.show();
    if should_maximize {
        let _ = window.maximize();
    }
    Ok(())
}

/// 按持久化状态摆好 `main` 窗口的尺寸与位置，此时窗口仍是隐藏的。
/// 返回 `true` 表示调用方应在显示窗口后对其执行 `maximize()`。
///
/// 任何早期返回都不改动窗口，调用方随后照常显示即可，不会出现「窗口不出现」。
fn restore_main_window(window: &tauri::WebviewWindow) -> Result<bool, String> {
    let Some(path) = window_state_path(window.app_handle()) else {
        return Ok(false);
    };
    let Ok(text) = std::fs::read_to_string(&path) else {
        return Ok(false);
    };
    let Ok(states) =
        serde_json::from_str::<std::collections::HashMap<String, SavedWindowState>>(&text)
    else {
        return Ok(false);
    };
    let Some(state) = states.get(window.label()) else {
        return Ok(false);
    };

    let kind = classify_saved_size(window, state);
    if kind == SavedSizeKind::Invalid && !state.maximized {
        log::warn!(
            target: "window",
            "ignoring invalid restored window size {}x{}; keeping the default size",
            state.width, state.height
        );
        // 保留配置里的默认尺寸，连位置都不动，避免把窗口丢到屏幕外
        return Ok(false);
    }
    if kind == SavedSizeKind::LooksMaximized && !state.maximized {
        log::warn!(
            target: "window",
            "restored size {}x{} at ({}, {}) looks like a maximized window recorded as normal; maximizing instead",
            state.width, state.height, state.x, state.y
        );
    }

    if state.maximized || kind == SavedSizeKind::LooksMaximized {
        // 最大化窗口的还原位置记录在 prev_*；绝不能把最大化时的尺寸当普通尺寸设置
        if state.prev_x != 0.0 || state.prev_y != 0.0 {
            let _ = window.set_position(tauri::PhysicalPosition::new(
                state.prev_x as i32,
                state.prev_y as i32,
            ));
        }
        return Ok(true);
    }

    let _ = window.set_position(tauri::PhysicalPosition::new(
        state.x as i32,
        state.y as i32,
    ));
    let _ = window.set_size(tauri::PhysicalSize::new(
        state.width as u32,
        state.height as u32,
    ));
    Ok(false)
}

/// `tauri-plugin-window-state` 写出的 `.window-state.json` 条目。
/// 字段类型按插件实际输出对齐，全部用 f64 兼容整数/浮点两种序列化形态；
/// 允许缺字段，避免某个窗口的条目不完整导致整个文件解析失败。
#[derive(serde::Deserialize)]
struct SavedWindowState {
    #[serde(default)]
    width: f64,
    #[serde(default)]
    height: f64,
    #[serde(default)]
    x: f64,
    #[serde(default)]
    y: f64,
    #[serde(default)]
    prev_x: f64,
    #[serde(default)]
    prev_y: f64,
    #[serde(default)]
    maximized: bool,
}

#[derive(PartialEq, Eq)]
enum SavedSizeKind {
    Usable,
    LooksMaximized,
    Invalid,
}

/// 判断持久化的尺寸能不能当普通窗口尺寸用。
///
/// 插件在快速最大化/还原时，`Resized` 事件里的 `is_maximized()` 与实际 `inner_size()`
/// 会错配，把最大化时的物理尺寸 + 屏幕原点记成 `maximized: false`。也可能写入远小于
/// 布局下限的值。这两种脏数据直接 set_size 都会让窗口尺寸异常。
fn classify_saved_size(
    window: &tauri::WebviewWindow,
    state: &SavedWindowState,
) -> SavedSizeKind {
    let Ok(Some(monitor)) = window.current_monitor() else {
        return SavedSizeKind::Usable;
    };
    let scale = monitor.scale_factor().max(1.0);
    let screen = monitor.size();
    let sw = screen.width as f64;
    let sh = screen.height as f64;
    // 插件通常写物理像素；兼容个别平台写逻辑像素的情况
    let covers_screen = |w: f64, h: f64| w >= sw * 0.9 && h >= sh * 0.9;
    let near_origin = state.x.abs() <= 16.0 && state.y.abs() <= 16.0;
    if near_origin
        && (covers_screen(state.width, state.height)
            || covers_screen(state.width * scale, state.height * scale))
    {
        return SavedSizeKind::LooksMaximized;
    }
    // 布局下限 960x720（逻辑像素），留 20% 余量；同时排除超过屏幕的非法尺寸
    let min_w = 960.0 * scale * 0.8;
    let min_h = 720.0 * scale * 0.8;
    if state.width < min_w || state.height < min_h || state.width > sw || state.height > sh {
        return SavedSizeKind::Invalid;
    }
    SavedSizeKind::Usable
}

/// 插件用 `app_config_dir()` 写状态文件；Windows 上 `app_data_dir()` 与之相同。
/// 优先与插件保持一致，读不到再回退，避免平台差异导致恢复/清理静默失效。
fn window_state_path(app: &tauri::AppHandle) -> Option<std::path::PathBuf> {
    use tauri::Manager;
    for candidate in [app.path().app_config_dir(), app.path().app_data_dir()] {
        if let Ok(dir) = candidate {
            let path = dir.join(".window-state.json");
            if path.is_file() {
                return Some(path);
            }
        }
    }
    None
}

/// 清理状态文件里历史遗留的一次性验证窗口条目（label 带 uuid，永不复用），
/// 配合插件的 `with_filter` 让文件不再无限膨胀。
pub fn cleanup_window_state_file(app: &tauri::AppHandle) {
    let Some(path) = window_state_path(app) else {
        return;
    };
    let Ok(text) = std::fs::read_to_string(&path) else {
        return;
    };
    let Ok(mut states) =
        serde_json::from_str::<std::collections::HashMap<String, serde_json::Value>>(&text)
    else {
        return;
    };
    let before = states.len();
    states.retain(|label, _| !label.starts_with("netease-comment-token-"));
    if states.len() != before {
        if let Ok(serialized) = serde_json::to_string_pretty(&states) {
            let _ = std::fs::write(&path, serialized);
        }
    }
}

