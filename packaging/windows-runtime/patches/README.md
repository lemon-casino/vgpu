# 运行时源码与依赖补丁

便携运行时由本仓库的 [Preview CI](../../../.github/workflows/runtime-preview.yml) 构建，使用以下源码分支。

| 组件 | 源码 | 维护范围 |
| :--- | :--- | :--- |
| Reims vGPU | [`lemon-casino/vgpu`](https://github.com/lemon-casino/vgpu/tree/master) | 基于 `steelbrain/reims-vgpu@720e9500b`（含 `STOP_REQUEST` 优雅关机、BAR 5 运行时多屏热插拔与新版预编译 kext/ROM、`rvg_graphics_device_snapshot_check` 与 5s 静默超时、Windows QMP 套接字与非稀疏复制修复、PR `#237` HEVC-alpha、surface cache >64 脏页防死锁与单调时钟修复），保留 `vm-suspend`（`LiveLog` + 地址捕获重放）、可配置释放热键 `window-release-shortcut`、窗口定制、`--disk-cache` / Windows 原始磁盘 `in-place` / `win32-native-aio` 与内置 `vendor/qemu/` |
| QEMU | 内置于 [`lemon-casino/vgpu`](https://github.com/lemon-casino/vgpu/tree/master/vendor/qemu)（`vendor/qemu/`） | 基于 `steelbrain/qemu-reims-vgpu@cb715e98d7`（含 `x-stop-request`、BAR 5 多屏热插拔、`rvg_graphics_device_snapshot_check`、PR `#26`~`#34` + `win32-clipboard`）+ Win32 64 位偏移/AppleSMC VMState/Win10 SIPI/动态 `fd_set` 修复 + Windows 原始磁盘（`\\?\Volume{...}`）与 `host_device` 原生 IOCP AIO 支持 |
| metal2vulkan | [`lemon-casino/metal2vulkan`](https://github.com/lemon-casino/metal2vulkan/tree/master) | 基于 `steelbrain/metal2vulkan@987069f5f0`（固定至 `df928352e4`，保留休眠块捕获重放 API + Places 纹理池隔离 + PR `#24` multi-draw-indirect） |
| reims-util | [`steelbrain/reims-util`](https://github.com/steelbrain/reims-util/tree/master) | OpenCore 与 macOS 安装介质，固定至 `92ec95fa5c`（支持 `--prev-lang` 语言保留） |

Reims vGPU 将 QEMU 源码直接合入 `vendor/qemu/` 目录（无外部子模块），用 `Cargo.toml` 和 `Cargo.lock` 固定 metal2vulkan，用 `crates/reims-ctl/src/reims_util.rs` 固定 reims-util。CI 根据这些源码与固定值构建，并在运行时清单和对应源码包中记录各组件的仓库及实际提交。

Alpha 编号与挂起兼容判定见 [Alpha 运行时编号与挂起兼容性规范](../versioning.md)。

## 构建时应用的依赖补丁

[`series.txt`](series.txt) 目前为空。临时补丁按清单顺序应用，冲突会停止构建。客户端的运行时包格式见[便携运行时规范](https://github.com/lemon-casino/UNR/blob/main/docs/portable-runtime-spec.md)。

---

## 关注中的上游 PR 与演进

跟踪仓库：[`steelbrain/reims-vgpu`](https://github.com/steelbrain/reims-vgpu) 与 [`steelbrain/reims-util`](https://github.com/steelbrain/reims-util)。

| 上游方向 / PR | 价值与影响 | 合入后的跟进动作 |
| :--- | :--- | :--- |
| `#153` 图形呈现 | Windows NVIDIA MAILBOX/FIFO 首帧优化，改善高帧率与首帧延迟 | 随每日 `alpha` 构建进入冒烟验证 |
| `#152` 平台层 | 原生 Windows Vulkan 后端，降低图形适配开销 | 升级运行时并对比帧率与稳定性 |
| `#107` 图形内存 | 采样纹理回读就地消费，减少内存拷贝 | 随运行时升级纳入 |
| `#123` 窗口体验 | `Ctrl+Alt+Enter` 运行中热切全屏 | 同步界面快捷键提示 |
| `#172` 窗口体验 | Windows 拖动窗口动态贴合，消除缩放黑边 | 验证多显示器与高 DPI 缩放 |
| `Win → Command` | 自由指针模式下 Windows 键映射 macOS Command | 合入后移除前端相关提示 |
| `reims-util` 语言参数 | 支持 `opencore --lang` 并在重建 OpenCore 时保留 `prev-lang:kbd` | 合入后可逐步简化本仓 `internal/opencore` 补丁重写 |

---

## 补丁退役检查表

每日构建会跳过已合入的等价补丁，并在日志中报告。确认后按以下步骤清理。

1. 删除 `patches/` 下对应的 `.patch` 文件，并同步更新 [`series.txt`](series.txt) 与本文件。
2. 等待下一次定时构建，或在 Reims vGPU fork 手动触发 [Preview 工作流](https://github.com/lemon-casino/vgpu/actions/workflows/runtime-preview.yml)。
3. 在真实宿主运行 [`smoke-runtime.ps1`](../scripts/smoke-runtime.ps1) 完成冒烟并人工确认后，将对应 Release 升级为 `stable`。
