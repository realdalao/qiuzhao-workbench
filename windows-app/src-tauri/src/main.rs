// 秋招工作台 · 桌面应用版外壳（Tauri v2，Windows / macOS 共用同一套代码）
//
// 复刻 Mac 版外壳（见仓库根目录「打包成Mac应用.sh」内嵌 Swift）的双向数据桥语义：
//   1. 数据文件固定放在系统应用数据根目录下的 QiuzhaoWorkbench\data.json——Windows 为
//      %APPDATA%\QiuzhaoWorkbench\data.json，macOS 为 ~/Library/Application Support/
//      QiuzhaoWorkbench/data.json（与既有 Mac 版一致）。实现上取 Tauri data_dir()（即系统
//      应用数据根目录）后强制拼 QiuzhaoWorkbench，不用 Tauri 默认按 identifier 分的目录；
//   2. 启动时把 data.json 内容注入为 window.__QZ_FILE_JSON__，桥接 JS 负责把它落进 localStorage；
//   3. 桥接 JS 钩住 localStorage.setItem：保存时把 {prevSaved, value} 交给原生命令 qz_save；
//      原生侧做版本校验——文件不存在、或文件 savedAt 与 prevSaved 表示同一时刻才写入；
//      否则判定数据已被外部（AI）更新，返回 conflict，桥接 JS 把文件数据推回页面、alert 并刷新；
//   4. 桥接 JS 每 5 秒调用 qz_read 拉文件内容，按 savedAt 的 Date.parse 比较仲裁（与 Mac 版
//      installBridge / syncTick 相同逻辑），文件较新则写入 localStorage 并 location.reload()；
//   5. 外部 http/https 链接（网申入口等）交给系统默认浏览器打开，不在应用内导航。
//
// 页面本体经 tauri.conf.json 的 frontendDist（../dist）以应用协议提供，保证 IPC 可用；
// 编译期同时用 include_str! 嵌入一份页面，仅作数据目录 index.html 缺失时的种子拷贝
// （与 Mac 版「包内种子」行为对齐），运行中的页面不从数据目录加载。

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::fs;
use std::path::PathBuf;

use serde_json::Value;
use tauri::{AppHandle, Manager, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_opener::OpenerExt;

/// 页面 localStorage 键名（分享版；桥接 JS 中同名使用，此处留作维护参照）
#[allow(dead_code)]
const LS_KEY: &str = "qz-single-db-v1";

/// 编译期嵌入的页面（路径：windows-app/dist/index.html，构建准备步骤从仓库根拷贝）
const EMBEDDED_PAGE: &str = include_str!("../../dist/index.html");

// ---------------------------------------------------------------------------
// 数据文件
// ---------------------------------------------------------------------------

fn data_dir(app: &AppHandle) -> PathBuf {
    // Tauri 的 data_dir() 即系统应用数据根目录：Windows 为 %APPDATA%（Roaming），
    // macOS 为 ~/Library/Application Support。在其下强制使用 QiuzhaoWorkbench 目录，
    // 与既有 Mac 版、Windows 版的数据位置保持一致（不用 identifier 子目录）。
    app.path()
        .data_dir()
        .expect("无法定位用户数据目录")
        .join("QiuzhaoWorkbench")
}

fn data_file(app: &AppHandle) -> PathBuf {
    data_dir(app).join("data.json")
}

fn read_data_file(app: &AppHandle) -> String {
    fs::read_to_string(data_file(app)).unwrap_or_default()
}

fn write_data_file(app: &AppHandle, content: &str) {
    let dir = data_dir(app);
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    // 先写临时文件再改名，尽量保证写入原子性（与 Mac 版 atomically 写入对齐）
    let tmp = dir.join("data.json.tmp");
    if fs::write(&tmp, content).is_ok() {
        let _ = fs::rename(&tmp, data_file(app));
    }
}

// ---------------------------------------------------------------------------
// savedAt 解析与版本比较（对应 Swift 的 savedAt / savedSameVersion）
// 数据里的 savedAt 是 ISO8601（如 2026-11-28T12:34:56.789Z 或带 +08:00 偏移）。
// 这里手写一个最小解析器换算成 Unix 毫秒，避免为此引入时间库依赖。
// ---------------------------------------------------------------------------

fn saved_at(json: &str) -> String {
    if json.is_empty() {
        return String::new();
    }
    match serde_json::from_str::<Value>(json) {
        Ok(v) => v
            .get("savedAt")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string(),
        Err(_) => String::new(),
    }
}

fn parse_iso8601_millis(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() < 20 {
        return None;
    }
    let num = |start: usize, len: usize| -> Option<i64> {
        let mut v: i64 = 0;
        for i in start..start + len {
            let c = *b.get(i)?;
            if !c.is_ascii_digit() {
                return None;
            }
            v = v * 10 + (c - b'0') as i64;
        }
        Some(v)
    };
    if b.get(4) != Some(&b'-') || b.get(7) != Some(&b'-') || b.get(13) != Some(&b':') || b.get(16) != Some(&b':') {
        return None;
    }
    let year = num(0, 4)?;
    let month = num(5, 2)?;
    let day = num(8, 2)?;
    let hour = num(11, 2)?;
    let minute = num(14, 2)?;
    let second = num(17, 2)?;

    let mut idx = 19;
    let mut millis: i64 = 0;
    if b.get(idx) == Some(&b'.') {
        idx += 1;
        let mut scale: i64 = 100;
        while let Some(c) = b.get(idx) {
            if !c.is_ascii_digit() {
                break;
            }
            if scale > 0 {
                millis += (*c - b'0') as i64 * scale;
                scale /= 10;
            }
            idx += 1;
        }
    }

    let offset_minutes: i64 = match b.get(idx) {
        Some(&b'Z') | Some(&b'z') => 0,
        Some(&b'+') | Some(&b'-') => {
            let sign: i64 = if b[idx] == b'-' { -1 } else { 1 };
            let oh = num(idx + 1, 2)?;
            let om = if b.get(idx + 3) == Some(&b':') {
                num(idx + 4, 2)?
            } else {
                num(idx + 3, 2)?
            };
            sign * (oh * 60 + om)
        }
        _ => return None,
    };

    // days-from-civil（Howard Hinnant 算法）
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;

    Some((((days * 24 + hour) * 60 + minute - offset_minutes) * 60 + second) * 1000 + millis)
}

/// 与 Swift savedSameVersion 相同：字符串相同，或解析后表示同一时刻
fn saved_same_version(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    match (parse_iso8601_millis(a), parse_iso8601_millis(b)) {
        (Some(x), Some(y)) => x == y,
        _ => false,
    }
}

// ---------------------------------------------------------------------------
// 原生命令（供桥接 JS 调用）
// ---------------------------------------------------------------------------

fn ok_json() -> String {
    "{\"status\":\"ok\"}".to_string()
}

/// 桥接 JS 每 5 秒调用：返回数据文件全文（不存在则空字符串）
#[tauri::command]
fn qz_read(app: AppHandle) -> String {
    read_data_file(&app)
}

/// 桥接 JS 在 localStorage 保存时调用。
/// 入参 payload 为 JSON 字符串：{"prevSaved": "页面基于的版本号", "value": "新数据全文"}
/// 返回 JSON 字符串：{"status":"ok"} 或 {"status":"conflict","file":"文件全文"}
#[tauri::command]
fn qz_save(app: AppHandle, payload: String) -> String {
    let parsed: Value = match serde_json::from_str(&payload) {
        Ok(v) => v,
        Err(_) => {
            // 旧格式兜底（与 Mac 版一致）：整段当作数据写入
            write_data_file(&app, &payload);
            return ok_json();
        }
    };
    let value = parsed
        .get("value")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let prev_saved = parsed
        .get("prevSaved")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    let file_str = read_data_file(&app);
    if value == file_str {
        return ok_json();
    }
    let file_saved = saved_at(&file_str);
    if file_str.is_empty() || file_saved.is_empty() || saved_same_version(&file_saved, &prev_saved) {
        // 正常顺延保存：文件没被别人动过
        write_data_file(&app, &value);
        ok_json()
    } else {
        // 文件已被外部（AI）更新，页面这次保存基于旧版本 → 拒绝并把文件全文回给桥接 JS
        serde_json::json!({ "status": "conflict", "file": file_str }).to_string()
    }
}

// ---------------------------------------------------------------------------
// 桥接 JS（改写自 Mac 版 installBridge，消息通道换成 Tauri IPC）
// ---------------------------------------------------------------------------

const BRIDGE_JS: &str = r##"
(function () {
  var KEY = 'qz-single-db-v1';
  if (!window.__TAURI__ || !window.__TAURI__.core || !window.__TAURI__.core.invoke) return;
  var invoke = window.__TAURI__.core.invoke;
  var origSet = localStorage.setItem.bind(localStorage);
  var origGet = localStorage.getItem.bind(localStorage);

  function savedAtOf(str) {
    if (!str) return '';
    try { return JSON.parse(str).savedAt || ''; } catch (e) { return ''; }
  }
  // 与 Mac 版相同的 savedAt 仲裁：能解析成时间就比时间，否则比字符串
  function newer(a, b) {
    if (a === b) return false;
    var ta = Date.parse(a || ''), tb = Date.parse(b || '');
    if (!isNaN(ta) && !isNaN(tb)) return ta > tb;
    return (a || '') > (b || '');
  }

  // 1) 种子：文件数据比页面本地数据新时，先落进 localStorage（页面初始化会读到）
  try {
    var f = window.__QZ_FILE_JSON__;
    if (f) {
      var cur = null;
      try { cur = origGet(KEY); } catch (e) {}
      if (newer(f.savedAt || '', savedAtOf(cur))) {
        origSet(KEY, JSON.stringify(f));
        if (document.readyState !== 'loading') location.reload();
      }
    }
  } catch (e) {}

  // 2) 保存钩子：本地保存同步落盘到 data.json，版本冲突时按原生返回推回文件数据
  if (!window.__QZ_HOOKED__) {
    window.__QZ_HOOKED__ = true;
    localStorage.setItem = function (k, v) {
      var prev = null;
      try { prev = origGet(k); } catch (e) {}
      origSet(k, v);
      if (k === KEY) {
        invoke('qz_save', { payload: JSON.stringify({ prevSaved: savedAtOf(prev), value: v }) })
          .then(function (res) {
            var r = null;
            try { r = JSON.parse(res); } catch (e) {}
            if (r && r.status === 'conflict' && typeof r.file === 'string') {
              try { origSet(KEY, r.file); } catch (e) {}
              alert('数据刚刚被外部更新\n你刚才的修改是基于旧版本做的，已自动刷新到最新数据，请重新操作一次。');
              location.reload();
            }
          })
          .catch(function () {});
      }
    };
  }

  // 3) 心跳：每 5 秒与数据文件仲裁一次（新者胜，与 Mac 版 syncTick 相同）
  function tick() {
    invoke('qz_read').then(function (file) {
      var page = '';
      try { page = origGet(KEY) || ''; } catch (e) {}
      if (!page && !file) return;
      if (page === file) return;
      if (!file) {
        invoke('qz_save', { payload: JSON.stringify({ prevSaved: '', value: page }) }).catch(function () {});
        return;
      }
      if (!page) {
        try { origSet(KEY, file); } catch (e) {}
        location.reload();
        return;
      }
      var pSaved = savedAtOf(page), fSaved = savedAtOf(file);
      if (!newer(pSaved, fSaved)) {
        // 文件较新（或同版本内容不同，文件优先，与 Mac 版一致）→ 推入页面刷新
        try { origSet(KEY, file); } catch (e) {}
        location.reload();
      } else {
        // 页面较新（钩子漏掉的保存）→ 抄回文件
        invoke('qz_save', { payload: JSON.stringify({ prevSaved: fSaved, value: page }) }).catch(function () {});
      }
    }).catch(function () {});
  }
  setInterval(tick, 5000);
})();
"##;

// ---------------------------------------------------------------------------
// 应用入口
// ---------------------------------------------------------------------------

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .invoke_handler(tauri::generate_handler![qz_save, qz_read])
        .setup(|app| {
            let handle = app.handle().clone();

            // 数据目录与页面种子：数据目录里没有 index.html 时，把包内页面拷一份过去
            // （与 Mac 版行为对齐；运行中的页面仍由 frontendDist 提供，见文件头说明）
            let dir = data_dir(&handle);
            let _ = fs::create_dir_all(&dir);
            let ext_index = dir.join("index.html");
            if !ext_index.exists() {
                let _ = fs::write(&ext_index, EMBEDDED_PAGE);
            }

            // 启动 shim：把 data.json 内容挂到 window 上（坏文件时注入 null，桥接 JS 会再仲裁）
            let file_json = read_data_file(&handle);
            let shim_json = if file_json.trim().is_empty() {
                "null".to_string()
            } else {
                match serde_json::from_str::<Value>(&file_json) {
                    Ok(v) => v.to_string(),
                    Err(_) => "null".to_string(),
                }
            };
            let shim = format!("window.__QZ_FILE_JSON__ = {};", shim_json);

            let nav_handle = handle.clone();
            let new_win_handle = handle.clone();

            WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("秋招工作台")
                .inner_size(1280.0, 860.0)
                .min_inner_size(900.0, 600.0)
                .resizable(true)
                .center()
                .initialization_script(&shim)
                .initialization_script(BRIDGE_JS)
                .on_navigation(move |url| {
                    // 外链（网申入口等）交给默认浏览器，应用内不导航
                    if url.scheme() == "http" || url.scheme() == "https" {
                        let _ = nav_handle.opener().open_url(url.as_str(), None::<&str>);
                        false
                    } else {
                        true
                    }
                })
                .on_new_window(move |url, _features| {
                    // target=_blank 的链接同样交给默认浏览器
                    if url.scheme() == "http" || url.scheme() == "https" {
                        let _ = new_win_handle.opener().open_url(url.as_str(), None::<&str>);
                    }
                    tauri::webview::NewWindowResponse::Deny
                })
                .build()?;

            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
