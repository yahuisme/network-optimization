"""Apply only owned settings; no host sysctl writes or initializer entrypoint."""
import unittest
import test_file_max


class ScopeTests(unittest.TestCase):
    run_shell = test_file_max.FileMaxTests.run_shell

    def test_all_generated_parameters_apply_and_read_back(self):
        for memory, buffer, queue, ceiling, conntrack in (
            (256, 8388608, 4096, 131072, 32768),
            (512, 8388608, 4096, 131072, 32768),
            (768, 16777216, 8192, 262144, 65536),
            (1024, 16777216, 8192, 262144, 65536),
            (2048, 33554432, 16384, 524288, 131072),
            (4096, 33554432, 16384, 524288, 131072),
            (8192, 67108864, 32768, 1048576, 262144),
        ):
            expected = {
                'net.core.default_qdisc': 'fq',
                'net.ipv4.tcp_congestion_control': 'bbr',
                'net.core.rmem_max': str(buffer), 'net.core.wmem_max': str(buffer),
                'net.core.rmem_default': '262144', 'net.core.wmem_default': '262144',
                'net.ipv4.tcp_rmem': f'8192 262144 {buffer}',
                'net.ipv4.tcp_wmem': f'8192 262144 {buffer}',
                'net.ipv4.udp_rmem_min': '16384', 'net.ipv4.udp_wmem_min': '16384',
                'net.core.somaxconn': str(queue), 'net.core.netdev_max_backlog': str(queue),
                'net.ipv4.tcp_max_syn_backlog': str(queue), 'net.ipv4.tcp_notsent_lowat': '16384',
                'net.ipv4.tcp_tw_reuse': '1', 'net.ipv4.tcp_timestamps': '1',
                'net.ipv4.tcp_fin_timeout': '30', 'net.ipv4.ip_local_port_range': '10000 65535',
                'net.ipv4.tcp_max_tw_buckets': '500000', 'net.ipv4.tcp_keepalive_time': '600',
                'net.ipv4.tcp_keepalive_intvl': '15', 'net.ipv4.tcp_keepalive_probes': '5',
                'net.netfilter.nf_conntrack_max': str(conntrack),
                'net.netfilter.nf_conntrack_tcp_timeout_established': '7200',
                'net.netfilter.nf_conntrack_tcp_timeout_time_wait': '120',
                'fs.file-max': str(max(262144, ceiling)), 'vm.swappiness': '10',
                'net.ipv4.tcp_mtu_probing': '1', 'net.ipv4.tcp_syncookies': '1',
            }
            with self.subTest(memory=memory):
                result = self.run_shell(f'TOTAL_MEM={memory}\n' + r'''
BBR_AVAILABLE=true
sysctl_supported() { return 0; }
calculate_parameters
configure_network
config_targets "$CONF_FILE"
''')
                assignments = [line.split('=', 1) for line in result.stdout.splitlines()
                               if '=' in line]
                self.assertEqual(len(assignments), 29)
                self.assertEqual(dict(assignments), expected)

    def test_invalid_system_info_stops_default_before_swap_or_config(self):
        for memory, cores in (('', '2'), ('invalid', '2'), ('0', '2'),
                              ('512', ''), ('512', '0'), ('512', 'invalid')):
            with self.subTest(memory=memory, cores=cores):
                result = self.run_shell(test_file_max.extract('get_system_info') + '\n' +
                                       test_file_max.extract('main') + f'''
free() {{ printf 'Mem: %s\\n' '{memory}'; }}
nproc() {{ printf '%s\\n' '{cores}'; }}
''' + r'''
systemd-detect-virt() { printf 'none\n'; return 1; }
pre_flight_checks() { :; }
show_optimization_plan() { touch mutated; }
configure_swap() { touch mutated; }
configure_network() { touch mutated; }
declare -f get_system_info calculate_parameters main free nproc systemd-detect-virt \
    pre_flight_checks show_optimization_plan configure_swap configure_network section \
    step warning error success > child.sh
printf "set -Eeuo pipefail\nBOLD='' NC='' SCRIPT_VERSION=test\nmain\n" >> child.sh
if bash child.sh; then exit 80; fi
[[ ! -e mutated ]]
''')
                self.assertIn('系统内存或 CPU', result.stderr)

    def test_bare_metal_and_valid_system_info_generate_expected_tier(self):
        self.run_shell(test_file_max.extract('get_system_info') + r'''
free() { printf 'Mem: 512 0 0\n'; }
nproc() { printf '2\n'; }
systemd-detect-virt() { printf 'none\n'; return 1; }
get_system_info
[[ $TOTAL_MEM = 512 && $CPU_CORES = 2 && $VIRT_TYPE = none ]]
[[ $FILE_MAX = 131072 && $BUFFER_MAX = 8388608 ]]
''')

    def test_system_info_reads_memory_under_non_english_locale(self):
        self.run_shell(test_file_max.extract('get_system_info') + r'''
unset LC_ALL
export LANG=de_DE.UTF-8
free() {
    if [[ ${LC_ALL:-} = C ]]; then printf 'Mem: 512 0 0\n'
    else printf 'Speicher: 512 0 0\n'; fi
}
nproc() { printf '2\n'; }
systemd-detect-virt() { printf 'none\n'; return 1; }
get_system_info
[[ $TOTAL_MEM = 512 && $CPU_CORES = 2 && $LANG = de_DE.UTF-8 ]]
[[ -z ${LC_ALL+x} ]]
''')

    def test_failed_info_commands_do_not_use_partial_output(self):
        for fault in ("free() { printf 'Mem: 512\\n'; return 7; }",
                      "nproc() { printf '2\\n'; return 7; }"):
            with self.subTest(fault=fault):
                self.run_shell(test_file_max.extract('get_system_info') + r'''
free() { printf 'Mem: 512\n'; }
nproc() { printf '2\n'; }
calculate_parameters() { touch calculated; }
''' + fault + r'''
if get_system_info; then exit 80; fi
[[ ! -e calculated ]]
''')

    def test_supported_probe_filters_keys_and_preflight_handles_missing_bbr(self):
        self.run_shell(test_file_max.extract('sysctl_supported') + '\n' +
                       test_file_max.extract('pre_flight_checks') + r'''
require_root() { :; }
modprobe() { printf '%s\n' "$1" >> modules; return 1; }
mkdir -p "$PWD/proc/sys/net/ipv4" "$PWD/proc/sys/vm"
printf 'cubic reno\n' > "$PWD/proc/sys/net/ipv4/tcp_available_congestion_control"
: > "$PWD/proc/sys/vm/swappiness"
pre_flight_checks
[[ $BBR_AVAILABLE = false && $(cat modules) = $'nf_conntrack\ntcp_bbr' ]]
apply_optimizations
[[ $(config_targets "$CONF_WRITE_FILE") = vm.swappiness=10 ]]
printf 'cubic bbr\n' > "$PWD/proc/sys/net/ipv4/tcp_available_congestion_control"
pre_flight_checks
[[ $BBR_AVAILABLE = true ]]
''')

    def test_plan_reports_owned_scope_without_mutations(self):
        for active in (False, True):
            with self.subTest(active=active):
                result = self.run_shell(test_file_max.extract('show_optimization_plan') + r'''
BOLD='' NC=''
BBR_AVAILABLE=true
mkdir -p "$PWD/proc/sys/net/netfilter"
: > "$PWD/proc/sys/net/netfilter/nf_conntrack_max"
''' + ('swapon() { printf "/dev/fixture\\n"; }' if active else 'swapon() { :; }') + r'''
show_optimization_plan
[[ ! -e calls ]]
''')
                self.assertIn('BBR：启用', result.stdout)
                self.assertIn('Conntrack：65536', result.stdout)
                self.assertIn('容量一致时保留' if active else '将按内存创建', result.stdout)

    def test_parser_and_root_guards_do_not_mutate(self):
        for args, expected in (
            ('--help', 0), ('-h', 0), ('--help extra', 2), ('-h extra', 2),
            ('restore extra', 2), ('uninstall extra', 2), ("'' extra", 2),
            ('unknown', 2), ("''", 2), ('restore', 1), ('uninstall', 1), ('', 1),
        ):
            with self.subTest(args=args):
                self.run_shell(test_file_max.extract('usage') + '\n' +
                               test_file_max.extract('require_root').replace('EUID', 'fixture_uid') + '\n' +
                               test_file_max.extract('pre_flight_checks') + '\n' +
                               test_file_max.extract('main') + r'''
BOLD='' NC='' SCRIPT_VERSION=test
fixture_uid=1000
id() { return 1; }
modprobe() { touch mutated; }
configure_swap() { touch mutated; }
configure_network() { touch mutated; }
''' + f'''
if (main {args}); then rc=0; else rc=$?; fi
[[ $rc = {expected} && ! -e mutated ]]
''')

    def test_uninstall_direct_does_not_scan_backups(self):
        for prepare, expected in (
            ('printf original > "$CONF_FILE"', 0),
            ('CONF_FILE="$PWD/missing/network.conf"', 0),
            ('printf original > "$CONF_FILE"; rm() { return 7; }', 7),
        ):
            with self.subTest(prepare=prepare):
                self.run_shell(test_file_max.extract('main') + r'''
require_root() { :; }
find() { touch scanned; return 9; }
''' + prepare + r'''
declare -f main require_root find section step warning success > child.sh
if declare -F rm >/dev/null; then declare -f rm >> child.sh; fi
printf 'set -Eeuo pipefail\nCONF_FILE=%q\nmain uninstall\n' "$CONF_FILE" >> child.sh
if bash child.sh; then rc=0; else rc=$?; fi
''' + f'[[ $rc = {expected} && ! -e scanned ]]\n' +
                               ('[[ -e "$CONF_FILE" ]]' if expected else '[[ ! -e "$CONF_FILE" ]]'))

    def test_uninstall_leaves_runtime_untouched(self):
        self.run_shell(test_file_max.extract('usage') + '\n' + test_file_max.extract('main') + r'''
BOLD='' NC='' SCRIPT_VERSION=test
require_root() { :; }
printf 'vm.swappiness=10\n' > "$CONF_FILE"
printf 'unchanged\n' > unrelated
sysctl() { printf 'changed\n' > unrelated; return 0; }
(main uninstall)
[[ ! -e "$CONF_FILE" && $(cat unrelated) = unchanged ]]
''')

    def test_restore_loads_only_backup_targets(self):
        self.run_shell(test_file_max.extract('usage') + '\n' + test_file_max.extract('main') + r'''
BOLD='' NC='' SCRIPT_VERSION=test
require_root() { :; }
printf 'vm.swappiness=10\n' > "$CONF_FILE"
printf '  ; keep=original\n# note=test\nvm.swappiness=30\n' > "$CONF_FILE.bak_test"
(main restore)
[[ $(cat vm.swappiness) = 30 ]]
if grep -Eq -- '--system|keep|note' calls; then exit 81; fi
''')

    def test_apply_does_not_reload_unrelated_settings(self):
        self.run_shell(r'''
# A --system loader would touch an unrelated forwarding setting.
printf '0\n' > ip_forward
eval "$(declare -f sysctl | sed '1s/sysctl/previous_sysctl/')"
sysctl() {
    if [[ "$1" = --system ]]; then
        printf '1\n' > ip_forward
        previous_sysctl -p "$CONF_FILE"
    else
        previous_sysctl "$@"
    fi
}
configure_network
[[ $(cat ip_forward) = 0 ]]
''')


if __name__ == '__main__':
    unittest.main()
