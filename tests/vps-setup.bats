#!/usr/bin/env bats

setup() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    SCRIPT="$REPO_ROOT/vps-setup.sh"
    TEST_TMP="$(mktemp -d)"

    # shellcheck source=/dev/null
    VPS_SETUP_SOURCE_ONLY=1 source "$SCRIPT"
    SETUP_DIR="$TEST_TMP/setup"
    mkdir -p "$SETUP_DIR"
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "CLI --help exits 0 and prints usage" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Ubuntu 22.04"* ]]
    [[ "$output" == *"Debian 12"* ]]
    [[ "$output" == *"--reset"* ]]
}

@test "CLI unknown flag fails with non-zero exit" {
    run bash "$SCRIPT" --no-such-flag
    [ "$status" -ne 0 ]
    [[ "$output" == *"Неизвестный аргумент"* ]]
}

@test "trim removes leading and trailing whitespace" {
    [ "$(trim "   hello world   ")" = "hello world" ]
    [ "$(trim $'\tvalue\t')" = "value" ]
    [ "$(trim "   ")" = "" ]
}

@test "ver_ge compares semantic and Ubuntu/Debian versions" {
    ver_ge "24.04" "22.04"
    ver_ge "22.04" "22.04"
    ver_ge "26.04" "22.04"
    ver_ge "13" "12"
    ver_ge "12" "12"
    ! ver_ge "20.04" "22.04"
    ! ver_ge "11" "12"
}

@test "is_supported_os accepts Ubuntu 22.04+ and Debian 12+" {
    is_supported_os "ubuntu" "Ubuntu" "22.04"
    [ "$OS_FAMILY" = "ubuntu" ]

    is_supported_os "ubuntu" "Ubuntu" "24.04"
    [ "$OS_FAMILY" = "ubuntu" ]

    is_supported_os "debian" "Debian GNU/Linux" "12"
    [ "$OS_FAMILY" = "debian" ]

    is_supported_os "debian" "Debian GNU/Linux" "13"
    [ "$OS_FAMILY" = "debian" ]
}

@test "is_supported_os rejects old Ubuntu, old Debian, missing version, and other OS" {
    ! is_supported_os "ubuntu" "Ubuntu" "20.04"
    ! is_supported_os "ubuntu" "Ubuntu" ""
    ! is_supported_os "debian" "Debian GNU/Linux" "11"
    ! is_supported_os "debian" "Debian GNU/Linux" ""
    ! is_supported_os "almalinux" "AlmaLinux" "9.4"
}

@test "validate_ip accepts valid IPv4 and IPv4 CIDR" {
    validate_ip "1.2.3.4"
    validate_ip "0.0.0.0"
    validate_ip "255.255.255.255"
    validate_ip "192.168.1.0/24"
    validate_ip "10.0.0.1/32"
    validate_ip "0.0.0.0/0"
}

@test "validate_ip rejects invalid IPv4 and CIDR" {
    ! validate_ip ""
    ! validate_ip "/"
    ! validate_ip "256.1.1.1"
    ! validate_ip "1.2.3.999"
    ! validate_ip "010.0.0.1"
    ! validate_ip "1.2.3.4/33"
    ! validate_ip "1.2.3.4/08"
    ! validate_ip "1.2.3.4/"
    ! validate_ip "1.2.3.4/24/1"
    ! validate_ip "1.2.3"
}

@test "validate_ip accepts valid IPv6 and IPv6 CIDR" {
    validate_ip "::1"
    validate_ip "::"
    validate_ip "fe80::1"
    validate_ip "2001:db8::1"
    validate_ip "2001:db8::/32"
    validate_ip "2001:db8::1/128"
    validate_ip "2001:0db8:85a3:0000:0000:8a2e:0370:7334"
    validate_ip "::ffff:192.0.2.1"
    validate_ip "2001:db8:1:2:3:4:192.0.2.1"
}

@test "validate_ip rejects invalid IPv6 and CIDR" {
    ! validate_ip ":::"
    ! validate_ip "2001::db8::1"
    ! validate_ip "2001:db8:1:2:3:4:5:6:7"
    ! validate_ip "gggg::1"
    ! validate_ip "2001:db8::/129"
    ! validate_ip "2001:db8::/"
    ! validate_ip "2001:db8:"
    ! validate_ip ":2001:db8"
    ! validate_ip "12345::1"
    ! validate_ip "2001:db8:1:2:3:4:5:192.0.2.1"
}

@test "parse_ssh_client_ip parses IPv4 and IPv6 and rejects invalid" {
    [ "$(parse_ssh_client_ip "203.0.113.10 54321 22")" = "203.0.113.10" ]
    [ "$(parse_ssh_client_ip "2001:db8::42 54321 22")" = "2001:db8::42" ]
    ! parse_ssh_client_ip ""
    ! parse_ssh_client_ip "not-an-ip 1234 22"
    ! parse_ssh_client_ip "10.0.0.0/24 1234 22"
}

@test "tmpfile_remove works cleanly under set -e for non-last element" {
    _TMPFILES=("$TEST_TMP/a" "$TEST_TMP/b" "$TEST_TMP/c")
    touch "${_TMPFILES[@]}"

    tmpfile_remove "$TEST_TMP/a"
    [ ! -f "$TEST_TMP/a" ]
    [ -f "$TEST_TMP/b" ]
    [ -f "$TEST_TMP/c" ]

    tmpfile_remove "$TEST_TMP/c"
    [ ! -f "$TEST_TMP/c" ]

    tmpfile_remove "$TEST_TMP/b"
    [ "${#_TMPFILES[@]}" -eq 0 ]
}

@test "save_state, load_state, step_done, and mark_done work" {
    ! step_done demo
    [ "$(load_state missing "fallback")" = "fallback" ]

    save_state username "alice"
    [ "$(load_state username "")" = "alice" ]

    mark_done demo >/dev/null
    step_done demo
}

@test "ask_yn accepts yes/no, retries invalid input, and handles spaces" {
    printf 'maybe\n  YES  \n' | ask_yn "Proceed?" >/dev/null
    ! (printf '  n \n' | ask_yn "Proceed?" >/dev/null)
}

@test "apply_sshd_config inserts directives before Match and hardens settings" {
    local cfg="$TEST_TMP/sshd_config"
    cat > "$cfg" << 'EOF'
Include /etc/ssh/sshd_config.d/*.conf
#PermitRootLogin prohibit-password
PubkeyAuthentication no
X11Forwarding yes
MaxAuthTries 6
MaxSessions 10
Match User git
    AllowTcpForwarding no
EOF

    local out="$TEST_TMP/sshd_out"
    apply_sshd_config "$cfg" "2222" "4" > "$out"

    local port_line match_line
    port_line=$(grep -n '^Port 2222$' "$out" | cut -d: -f1)
    match_line=$(grep -n '^Match User git$' "$out" | cut -d: -f1)
    (( port_line < match_line ))

    grep -qxF 'PermitRootLogin no' "$out"
    grep -qxF 'PubkeyAuthentication yes' "$out"
    grep -qxF 'PasswordAuthentication no' "$out"
    grep -qxF 'KbdInteractiveAuthentication no' "$out"
    grep -qxF 'X11Forwarding no' "$out"
    grep -qxF 'MaxAuthTries 3' "$out"
    grep -qxF 'MaxSessions 4' "$out"
}

@test "apply_sshd_dropin updates tab-separated directives" {
    local dropin="$TEST_TMP/50-cloud.conf"
    printf 'PasswordAuthentication\tyes\nKbdInteractiveAuthentication\tyes\nPermitRootLogin\tyes\nPubkeyAuthentication\tno\nPort\t22\n' > "$dropin"

    local out="$TEST_TMP/dropin.out"
    apply_sshd_dropin "$dropin" "2222" > "$out"

    grep -qxF 'PasswordAuthentication no' "$out"
    grep -qxF 'KbdInteractiveAuthentication no' "$out"
    grep -qxF 'PermitRootLogin no' "$out"
    grep -qxF 'PubkeyAuthentication yes' "$out"
    grep -qxF 'Port 2222' "$out"
}

@test "set_unattended_param preserves prose comments and updates only first directive" {
    local conf="$TEST_TMP/50unattended"
    cat > "$conf" << 'EOF'
// See Unattended-Upgrade::Remove-Unused-Dependencies "true" for details
//Unattended-Upgrade::Remove-Unused-Dependencies "false";
//Unattended-Upgrade::Automatic-Reboot "false";
//Unattended-Upgrade::Automatic-Reboot-Time "02:00";
//Unattended-Upgrade::Automatic-Reboot-Time "03:00";
EOF

    set_unattended_param "Unattended-Upgrade::Remove-Unused-Dependencies" "true"  "$conf"
    set_unattended_param "Unattended-Upgrade::Automatic-Reboot"           "false" "$conf"
    set_unattended_param "Unattended-Upgrade::Automatic-Reboot-Time"      "04:00" "$conf"
    set_unattended_param "Unattended-Upgrade::Missing-Key"                "yes"   "$conf"

    grep -qxF '// See Unattended-Upgrade::Remove-Unused-Dependencies "true" for details' "$conf"
    grep -qxF 'Unattended-Upgrade::Remove-Unused-Dependencies "true";' "$conf"
    grep -qxF 'Unattended-Upgrade::Automatic-Reboot "false";' "$conf"
    grep -qxF 'Unattended-Upgrade::Automatic-Reboot-Time "04:00";' "$conf"
    grep -qxF '//Unattended-Upgrade::Automatic-Reboot-Time "03:00";' "$conf"
    grep -qxF 'Unattended-Upgrade::Missing-Key "yes";' "$conf"
}
