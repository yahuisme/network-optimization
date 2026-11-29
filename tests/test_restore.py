"""Restore exercises the production transaction with private paths/sysctl mocks."""
import unittest
import test_file_max


class RestoreTests(unittest.TestCase):
    run_shell = test_file_max.FileMaxTests.run_shell

    def run_restore(self, body):
        return self.run_shell(test_file_max.extract('usage') + '\n' +
                              test_file_max.extract('main') + r'''
BOLD='' NC='' SCRIPT_VERSION=test
require_root() { :; }
printf 'vm.swappiness=10\n' > "$CONF_FILE"
printf 'vm.swappiness=30\n' > "$CONF_FILE.bak_test"
printf '60\n' > vm.swappiness
''' + body)

    def test_rotation_keeps_newest_three_and_uses_backup_creation_time(self):
        self.run_shell(r'''
printf live > "$CONF_FILE"
touch -m -d @1 "$CONF_FILE"
first="$CONF_FILE.bak_"$'old\nname'
second="$CONF_FILE.bak_older space"
third="$CONF_FILE.bak_"$'recent\n'
fourth="$CONF_FILE.bak_recent space"
for file in "$first" "$second" "$third" "$fourth"; do printf old > "$file"; done
touch -m -d @10 "$first"
touch -m -d @20 "$second"
touch -m -d @30 "$third"
touch -m -d @40 "$fourth"
manage_backups "$CONF_FILE"
backups=("$CONF_FILE".bak_*)
[[ ${#backups[@]} = 3 && ! -e "$first" && ! -e "$second" && -f "$third" && -f "$fourth" ]]
for file in "${backups[@]}"; do
    if [[ "$file" != "$third" && "$file" != "$fourth" ]]; then
        [[ $(cat "$file") = live && $(stat -c %Y "$file") -gt 40 ]]
    fi
done
''')

    def test_failed_rotation_inventory_preserves_every_backup(self):
        self.run_shell(r'''
printf live > "$CONF_FILE"
for index in 1 2 3 4; do
    printf 'backup-%s\n' "$index" > "$CONF_FILE.bak_$index"
    touch -m -d "@$index" "$CONF_FILE.bak_$index"
done
find() { command find "$@"; return 7; }
if manage_backups "$CONF_FILE"; then exit 80; fi
for index in 1 2 3 4; do
    [[ $(cat "$CONF_FILE.bak_$index") = "backup-$index" ]]
done
[[ -z $(compgen -G "$CONF_FILE.inventory.*") ]]
''')

    def test_restore_preserves_newlines_in_latest_backup_name(self):
        self.run_restore(r'''
backup="$CONF_FILE.bak_"$'newest\n'
printf 'vm.swappiness=45\n' > "$backup"
touch -m -d @100 "$CONF_FILE.bak_test"
touch -m -d @200 "$backup"
(main restore)
[[ $(cat vm.swappiness) = 45 ]]
[[ $(cat "$backup") = vm.swappiness=45 ]]
''')

    def test_failed_apply_does_not_rotate_older_backups(self):
        self.run_shell(r'''
printf 'vm.swappiness=45\n' > "$CONF_FILE"
for index in 1 2 3; do
    printf 'backup-%s\n' "$index" > "$CONF_FILE.bak_$index"
    touch -m -d "@$index" "$CONF_FILE.bak_$index"
done
LOADER_RC=7
if configure_network; then exit 80; else [[ $? = 7 ]]; fi
[[ -e loaded && $(cat "$CONF_FILE") = vm.swappiness=45 && $(cat vm.swappiness) = 60 ]]
for index in 1 2 3; do [[ $(cat "$CONF_FILE.bak_$index") = "backup-$index" ]]; done
backups=("$CONF_FILE".bak_*)
[[ ${#backups[@]} = 3 ]]
''')

    def test_backup_copy_failure_after_commit_keeps_previous_config(self):
        result = self.run_shell(r'''
printf 'vm.swappiness=45\n' > "$CONF_FILE"
cp() {
    if [[ "${@: -1}" = "$CONF_FILE".archive.* || "${@: -1}" = "$CONF_FILE".bak_* ]]; then
        printf 'partial\n' > "${@: -1}"
        [[ -z $(compgen -G "$CONF_FILE.bak_*") ]] || touch exposed_partial_backup
        touch backup_copy_attempted
        return 1
    fi
    command cp "$@"
}
if configure_network; then exit 80; fi
[[ -e backup_copy_attempted && -e loaded && $(cat vm.swappiness) = 10 ]]
previous=("$CONF_FILE".previous.*)
[[ ${#previous[@]} = 1 && $(cat "${previous[0]}") = vm.swappiness=45 ]]
[[ ! -e exposed_partial_backup && -z $(compgen -G "$CONF_FILE.bak_*") && -z $(compgen -G "$CONF_FILE.archive.*") ]]
''')
        self.assertIn('已应用配置', result.stderr)

    def test_identical_settings_reruns_do_not_rotate_recovery_backup(self):
        self.run_restore(r'''
rm -- "$CONF_FILE.bak_test"
printf 'vm.swappiness=45\n' > "$CONF_FILE"
date() { printf 'test stamp %s\n' "$stamp"; }
for stamp in 1 2 3 4 5; do
    configure_network
    [[ $(cat vm.swappiness) = 10 ]]
done
backups=("$CONF_FILE".bak_*)
[[ ${#backups[@]} = 1 ]]
[[ $(cat "${backups[0]}") = vm.swappiness=45 ]]
(main restore)
[[ $(cat vm.swappiness) = 45 ]]
''')

    def test_backup_comparison_failure_preserves_previous_config(self):
        result = self.run_shell(r'''
printf 'vm.swappiness=45\n' > "$CONF_FILE"
diff() { touch compare_attempted; return 2; }
if configure_network; then exit 80; else [[ $? = 1 ]]; fi
[[ -e compare_attempted && -e loaded && $(cat vm.swappiness) = 10 ]]
previous=("$CONF_FILE".previous.*)
[[ ${#previous[@]} = 1 && $(cat "${previous[0]}") = vm.swappiness=45 ]]
[[ -z $(compgen -G "$CONF_FILE.bak_*") ]]
''')
        self.assertIn('备份管理失败', result.stderr)

    def test_failed_backup_inventory_never_loads_partial_results(self):
        result = self.run_restore(r'''
find() { command find "$@"; return 7; }
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 && $(cat vm.swappiness) = 60 ]]
[[ ! -e loaded ]]
''')
        self.assertIn('备份列表', result.stderr)

    def test_failed_load_or_readback_restores_config_and_runtime(self):
        for fault in ('LOADER_RC=7', 'OTHER_OVERRIDE=31'):
            with self.subTest(fault=fault):
                self.run_restore(fault + r'''
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 ]]
[[ $(cat vm.swappiness) = 60 ]]
[[ $(cat "$CONF_FILE.bak_test") = vm.swappiness=30 ]]
! grep -q -- '--system' calls
''')

    def test_snapshot_failure_does_not_replace_current_config(self):
        self.run_restore(r'''
sysctl() { return 1; }
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 ]]
''')

    def test_restore_lookup_missing_and_no_backup_are_not_success(self):
        for fault in ('rm -- "$CONF_FILE.bak_test"', 'find() { return 7; }'):
            with self.subTest(fault=fault):
                result = self.run_restore(fault + r'''
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 && $(cat vm.swappiness) = 60 ]]
[[ ! -e loaded && -z $(compgen -G "$CONF_FILE.inventory.*") ]]
''')
                self.assertNotIn('SUCCESS', result.stdout)

    def test_empty_or_failed_backup_staging_preserves_current_state(self):
        for fault in (
            ': > "$CONF_FILE.bak_test"',
            '''cp() { if [[ "$1" = -- && "$2" = *.bak_* ]]; then
                printf partial > "$3"; return 1; fi; command cp "$@"; }''',
        ):
            with self.subTest(fault=fault):
                self.run_restore(fault + r'''
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 && $(cat vm.swappiness) = 60 ]]
[[ ! -e loaded ]]
[[ -z $(compgen -G "$CONF_FILE.tmp.*") ]]
''')

    def test_missing_config_and_symlink_config(self):
        for prepare, verify in (
            ('rm "$CONF_FILE"', '[[ ! -e "$CONF_FILE" ]]'),
            ('mv "$CONF_FILE" owned; ln -s "$PWD/owned" "$CONF_FILE"; chmod 640 owned',
             '[[ -L "$CONF_FILE" && $(cat owned) = vm.swappiness=10 && $(stat -c %a owned) = 640 ]]'),
        ):
            with self.subTest(prepare=prepare):
                self.run_restore(prepare + '\nLOADER_RC=7\n' + r'''
if (main restore); then exit 80; fi
[[ $(cat vm.swappiness) = 60 ]]
''' + verify)

    def test_failed_config_recovery_does_not_skip_runtime_recovery(self):
        self.run_restore(r'''
LOADER_RC=7
cp() { if [[ "$*" = *.previous.* && -e loaded ]]; then return 1; fi; command cp "$@"; }
if (main restore); then exit 80; fi
[[ $(cat vm.swappiness) = 60 ]]
[[ -n $(compgen -G "$CONF_FILE.previous.*") ]]
''')

    def test_failed_runtime_recovery_keeps_exact_snapshot(self):
        self.run_restore(r'''
LOADER_RC=7
eval "$(declare -f sysctl | sed '1s/sysctl/mock_sysctl/')"
sysctl() { if [[ "$1" = -w ]]; then return 1; fi; mock_sysctl "$@"; }
if (main restore); then exit 80; fi
[[ $(cat "$CONF_FILE") = vm.swappiness=10 ]]
snapshots=("$CONF_FILE".runtime.*)
[[ ${#snapshots[@]} = 1 && $(cat "${snapshots[0]}") = vm.swappiness=60 ]]
''')

    def test_restore_does_not_require_hardware_detection(self):
        self.run_restore(r'''
unset VM_TIER TOTAL_MEM CPU_CORES FILE_MAX
(main restore)
[[ $(cat vm.swappiness) = 30 ]]
''')

    def test_restore_preserves_transaction_signal_status(self):
        for rc in (130, 143):
            with self.subTest(rc=rc):
                self.run_restore(f'''
configure_network() {{ [[ "$1" = "$CONF_FILE.bak_test" ]] || return 99; return {rc}; }}
if (main restore); then exit 80; else [[ $? = {rc} ]]; fi
''')

    def test_success_does_not_take_over_other_files_or_rotate_backup(self):
        self.run_restore(r'''
mkdir "$PWD/etc"
printf 'vm.swappiness=99\n' > "$PWD/etc/user.conf"
(main restore)
[[ $(cat vm.swappiness) = 30 ]]
[[ $(cat "$PWD/etc/user.conf") = vm.swappiness=99 ]]
backups=("$CONF_FILE".bak_*)
[[ ${#backups[@]} = 1 ]]
''')
