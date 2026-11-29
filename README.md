# VPS BBR 一键网络优化脚本

版本：`v26.11.29`

调整 Linux VPS 的 TCP 参数和 Swap。内核支持 BBR 时启用 BBR。

## 使用

需要 **root** 和 `curl`。运行后直接应用，不另行确认。

```bash
curl -fsSLo network-optimization.sh https://raw.githubusercontent.com/yahuisme/network-optimization/main/script.sh && bash network-optimization.sh
```

**Swap**：内存 ≤512 MiB 配 512 MiB，513–1024 MiB 配 1024 MiB，超过 1024 MiB 配 2048 MiB。现有总量与目标不同时，脚本停用全部现有 Swap（含分区），改用 `/swapfile`；磁盘空间不足则跳过替换。确认新 Swap 已启用后才替换 `/etc/fstab` 中的 Swap 条目。

## 恢复与卸载

完成上方下载后，可执行：

```bash
bash network-optimization.sh restore    # 恢复并加载最近一次本脚本配置备份
bash network-optimization.sh uninstall  # 仅删除本脚本配置，当前运行参数不变
bash network-optimization.sh --help     # 查看帮助
```

两条命令都不会撤销 Swap 调整、恢复其他配置中被注释的参数，或重置内核默认值。

## 配置说明

- 配置写入 `/etc/sysctl.d/99-network-optimization.conf`，仅加载并逐项验证本脚本配置；内核不支持的参数跳过，`fs.file-max` 保留现有更高上限。
- 仅在配置变更并验证成功后轮转备份；仅生成时间变化不轮转。备份管理失败会保留并提示原配置快照位置。
- 其他配置中的同名参数先备份再注释，无关设置保留；原件保存在对应文件的 `.network-backup.*` 中。
- 应用失败或收到 `TERM` / `INT` 时，脚本尝试恢复正在修改的配置，不撤销已完成的步骤。恢复不完整时保留报出的备份；强制结束或断电不保证恢复。请勿并发运行。
- `restore` 仅接受本脚本生成且未经编辑的备份，不支持以 `-` 开头等扩展语法，也不会重新接管其他配置。
- 重启后检查 Conntrack 参数：本脚本不新增模块启动配置，能否加载这些参数取决于系统的模块加载顺序。
