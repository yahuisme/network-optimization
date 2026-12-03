# VPS BBR 一键网络优化脚本

版本：`v26.12.04`

## 使用

以 **root** 在 Linux VPS 上运行，需 Bash 和 `curl`。命令会直接应用优化，不另行确认。

**现有 Swap 总量与目标不同时，脚本可能停用所有现有 Swap（含分区），改用 `/swapfile` 并更新 `/etc/fstab`。**

```bash
curl -fsSLo network-optimization.sh https://raw.githubusercontent.com/yahuisme/network-optimization/main/script.sh && bash network-optimization.sh
```

调整 TCP 参数，内核支持时启用 BBR。配置写入 `/etc/sysctl.d/99-network-optimization.conf`；其他配置中的同名参数会先备份再注释。

## 恢复与卸载

`bash network-optimization.sh restore` 恢复并加载最近一次脚本配置备份；`bash network-optimization.sh uninstall` 仅删除脚本配置，当前运行参数不变。两者都不撤销 Swap 调整，也不恢复其他配置中被注释的参数。

参数：`bash network-optimization.sh --help`。请勿并发运行；恢复失败时，保留脚本报出的备份。
