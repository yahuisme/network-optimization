# 隔离维护测试

先完整审读 `script.sh` 和测试源码，**不要执行或 source 原脚本入口，包含 `--help`**。这些测试只提取所需的真实函数，系统路径转到私有 fixture，sysctl、Swap、模块与分配命令使用 mock；`findmnt` 仅读取私有 fstab。

在仓库目录执行（先确认共同 slice 的 `MemoryMax` ≤4 GiB、`MemorySwapMax=0`）：

```bash
systemd-run --quiet --pipe --wait --collect --slice=hermes-vps-audit.slice \
  -p MemoryMax=1G -p MemorySwapMax=0 --working-directory="$PWD" \
  --setenv=TMPDIR=/root/.hermes/cache/scratch --setenv=PYTHONDONTWRITEBYTECODE=1 \
  python3 -m unittest discover -s tests -v
```

静态检查也放在相同隔离范围：

```bash
systemd-run --quiet --pipe --wait --collect --slice=hermes-vps-audit.slice \
  -p MemoryMax=1G -p MemorySwapMax=0 --working-directory="$PWD" \
  --setenv=TMPDIR=/root/.hermes/cache/scratch --setenv=PYTHONDONTWRITEBYTECODE=1 \
  bash -c 'bash -n script.sh && shellcheck script.sh'
```

- `test_file_max.py`：最小值语义、目标解析、加载/读回失败及局部恢复；作为共享函数提取和 mock 边界。
- `test_restore.py`：完整备份清单、NUL 路径、三份轮转、恢复成功/失败及证据保留。
- `test_scope.py`：参数/权限入口、系统信息、四档全部 29 键、支持探测和只加载 owned file。
- `test_takeover.py`：同值接管、别名/权限、通配符与无关字节保留、多文件失败恢复。
- `test_swap.py`：自动容量、fstab 快路径/短写、替换、优先级/discard、失败恢复。
- `test_signals.py`：真实 INT/TERM 发送到隔离 shell，在 mocked mutation 完成后恢复并保留信号状态。

提取 `manage_backups` 或恢复入口时也要提取 `list_backups`。不要用 `if main` 证明默认入口的 errexit；测试直接 child shell 调用，且只导出所需函数，避免 heredoc 中的格式内容被 `declare -f` 改写。

以上是私有文件与内核 API 边界模拟，不证明真实 sysctl/Swap 已生效，不覆盖发行版重启顺序、真实内存压力、掉电或 SIGKILL。不得将测试扩展成操作宿主的调优、部署或构建。
