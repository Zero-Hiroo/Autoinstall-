
#!/usr/bin/env bash

# ==================================================
# ZERO VPS MANAGER
# Ubuntu + Pterodactyl Panel + Wings
# RAM / SWAP / CLEANER / DOCKER / MONITOR
# ==================================================

set -Eeuo pipefail

SWAP_FILE="/swapfile"
SYSCTL_FILE="/etc/sysctl.d/99-zero-swap.conf"
PANEL_DIR="/var/www/pterodactyl"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Jalankan sebagai root!${NC}"
    exit 1
fi

pause() {
    echo
    read -rp "Tekan Enter untuk kembali..."
}

confirm() {
    local answer
    read -rp "$1 (y/N): " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

header() {
    clear
    echo -e "${CYAN}"
    echo "=========================================="
    echo "             ZERO VPS MANAGER"
    echo "       Ubuntu / Pterodactyl Edition"
    echo "=========================================="
    echo -e "${NC}"
}

# ==================================================
# SWAP MANAGER
# ==================================================

show_swap() {
    echo -e "${CYAN}===== MEMORY & SWAP =====${NC}"
    free -h
    echo
    swapon --show
}

setup_swap() {
    local SIZE="$1"
    local BYTES=$((SIZE * 1024 * 1024 * 1024))

    echo -e "${YELLOW}Menyiapkan SWAP ${SIZE}GB...${NC}"

    if [[ -e "$SWAP_FILE" ]] &&
       ! swapon --show=NAME | grep -Fxq "$SWAP_FILE"; then
        echo -e "${RED}File /swapfile sudah ada tetapi bukan SWAP aktif.${NC}"
        return 1
    fi

    local AVAILABLE
    AVAILABLE=$(df -PB1 / | awk 'NR==2 {print $4}')

    if (( AVAILABLE < BYTES + 1073741824 )); then
        echo -e "${RED}Storage tidak cukup!${NC}"
        return 1
    fi

    if swapon --show=NAME | grep -Fxq "$SWAP_FILE"; then
        echo -e "${YELLOW}Mematikan SWAP lama...${NC}"
        if ! swapoff "$SWAP_FILE"; then
            echo -e "${RED}RAM tidak cukup untuk mematikan SWAP lama.${NC}"
            return 1
        fi
    fi

    rm -f "$SWAP_FILE"

    if ! fallocate -l "${SIZE}G" "$SWAP_FILE"; then
        rm -f "$SWAP_FILE"
        dd if=/dev/zero of="$SWAP_FILE" bs=1M \
            count=$((SIZE * 1024)) status=progress
    fi

    chmod 600 "$SWAP_FILE"
    mkswap "$SWAP_FILE"
    swapon "$SWAP_FILE"

    sed -i '\|^[[:space:]]*/swapfile[[:space:]]|d' /etc/fstab
    echo "$SWAP_FILE none swap sw 0 0" >> /etc/fstab

    cat > "$SYSCTL_FILE" <<'EOF'
vm.swappiness=10
vm.vfs_cache_pressure=100
EOF

    sysctl --system >/dev/null

    echo -e "${GREEN}SWAP ${SIZE}GB berhasil dibuat!${NC}"
    show_swap
}

remove_swap() {
    if ! swapon --show=NAME | grep -Fxq "$SWAP_FILE"; then
        echo "SWAP /swapfile tidak aktif."
        return
    fi

    if ! confirm "Hapus SWAP /swapfile?"; then
        return
    fi

    if ! swapoff "$SWAP_FILE"; then
        echo -e "${RED}Gagal mematikan SWAP. RAM mungkin tidak cukup.${NC}"
        return 1
    fi

    sed -i '\|^[[:space:]]*/swapfile[[:space:]]|d' /etc/fstab
    rm -f "$SWAP_FILE"
    rm -f "$SYSCTL_FILE"

    sysctl -w vm.swappiness=60 >/dev/null

    echo -e "${GREEN}SWAP berhasil dihapus.${NC}"
}

# ==================================================
# APT CLEANER
# ==================================================

clean_apt() {
    echo -e "${CYAN}Membersihkan cache APT...${NC}"

    if ! confirm "Lanjutkan pembersihan APT?"; then
        return
    fi

    apt-get clean
    apt-get autoclean

    echo -e "${GREEN}APT cache berhasil dibersihkan.${NC}"
}

clean_autoremove() {
    echo "Paket berikut akan diperiksa oleh APT:"
    apt-get --simulate autoremove

    if confirm "Hapus paket yang dinyatakan tidak diperlukan APT?"; then
        apt-get autoremove
    fi
}

# ==================================================
# JOURNAL LOG CLEANER
# ==================================================

clean_journal() {
    echo -e "${CYAN}Journal log sekarang:${NC}"
    journalctl --disk-usage

    echo
    echo "Pilihan:"
    echo "[1] Simpan 3 hari"
    echo "[2] Simpan 7 hari"
    echo "[3] Simpan 14 hari"
    echo "[4] Simpan 30 hari"

    read -rp "Pilih: " choice

    case "$choice" in
        1) TIME="3d" ;;
        2) TIME="7d" ;;
        3) TIME="14d" ;;
        4) TIME="30d" ;;
        *) echo "Pilihan tidak valid."; return ;;
    esac

    if confirm "Hapus journal log yang lebih lama dari $TIME?"; then
        journalctl --vacuum-time="$TIME"
        journalctl --disk-usage
    fi
}

# ==================================================
# TEMP CLEANER
# ==================================================

clean_temp() {
    echo "Temporary files akan dibersihkan menggunakan systemd-tmpfiles."
    echo "File yang masih dianggap aktif oleh aturan sistem akan dipertahankan."

    if confirm "Jalankan pembersihan temporary files?"; then
        systemd-tmpfiles --clean
        echo -e "${GREEN}Pembersihan temporary selesai.${NC}"
    fi
}

# ==================================================
# PTERODACTYL PANEL LOG CLEANER
# ==================================================

clean_panel_logs() {
    local DIR="$PANEL_DIR/storage/logs"

    if [[ ! -d "$DIR" ]]; then
        echo -e "${RED}Folder log Panel tidak ditemukan: $DIR${NC}"
        echo "Ubah PANEL_DIR di bagian atas script jika instalasi berbeda."
        return
    fi

    echo "Lokasi: $DIR"
    echo "File log yang lebih lama dari 30 hari:"
    find "$DIR" -maxdepth 1 -type f -name '*.log*' -mtime +30 -print

    echo
    if confirm "Hapus hanya file log Panel yang lebih lama dari 30 hari?"; then
        find "$DIR" -maxdepth 1 -type f -name '*.log*' \
            -mtime +30 -delete
        echo -e "${GREEN}Log lama berhasil dibersihkan.${NC}"
    fi
}

# ==================================================
# DOCKER CLEANER
# ==================================================

docker_status() {
    if ! command -v docker >/dev/null 2>&1; then
        echo "Docker tidak terpasang."
        return
    fi

    docker system df
    echo
    docker stats --no-stream 2>/dev/null || true
}

docker_clean() {
    if ! command -v docker >/dev/null 2>&1; then
        echo "Docker tidak ditemukan."
        return
    fi

    echo "Preview Docker cleanup:"
    docker image ls -f dangling=true
    docker builder du 2>/dev/null || true

    echo
    echo "Yang akan dibersihkan:"
    echo "- Dangling images"
    echo "- Build cache yang tidak digunakan"

    echo
    echo "Container, volume, database, dan image aktif tidak dihapus."

    if confirm "Lanjutkan Docker cleanup?"; then
        docker image prune -f
        docker builder prune -f
        echo -e "${GREEN}Docker cleanup selesai.${NC}"
    fi
}

# ==================================================
# DISK ANALYZER
# ==================================================

disk_analyzer() {
    echo -e "${CYAN}===== DISK USAGE =====${NC}"
    df -h

    echo
    echo -e "${CYAN}===== ROOT DIRECTORY =====${NC}"
    du -xhd1 / 2>/dev/null | sort -h | tail -15

    echo
    echo -e "${CYAN}===== DOCKER DIRECTORY =====${NC}"
    if [[ -d /var/lib/docker ]]; then
        du -sh /var/lib/docker 2>/dev/null
    fi

    echo
    echo -e "${CYAN}===== PTERODACTYL =====${NC}"
    if [[ -d "$PANEL_DIR" ]]; then
        du -sh "$PANEL_DIR" 2>/dev/null
    fi
}

# ==================================================
# RAM MONITOR
# ==================================================

ram_monitor() {
    echo -e "${CYAN}===== RAM MONITOR =====${NC}"
    free -h

    echo
    echo "Top RAM processes:"
    ps aux --sort=-%mem | head -15

    echo
    echo "OOM events:"
    journalctl -k -b --no-pager 2>/dev/null |
        grep -iE 'oom|out of memory|killed process' |
        tail -10 || true
}

# ==================================================
# SERVICE MONITOR
# ==================================================

service_monitor() {
    echo -e "${CYAN}===== SERVICE MONITOR =====${NC}"

    for service in wings docker nginx mariadb mysql redis-server; do
        if systemctl list-unit-files "${service}.service" \
            --no-legend 2>/dev/null | grep -q "$service"; then
            printf "%-15s : " "$service"
            systemctl is-active "$service" || true
        fi
    done
}

# ==================================================
# MAIN MENU
# ==================================================

while true; do
    header

    echo " [1] SWAP 2 GB"
    echo " [2] SWAP 4 GB"
    echo " [3] SWAP 6 GB"
    echo " [4] SWAP 8 GB"
    echo " [5] SWAP 12 GB"
    echo " [6] SWAP 16 GB"
    echo " [7] Hapus SWAP"
    echo " [8] Cek RAM & SWAP"
    echo "------------------------------------------"
    echo " [9] Clear APT Cache"
    echo " [10] APT Autoremove"
    echo " [11] Clear Journal Logs"
    echo " [12] Clear Temporary Files"
    echo " [13] Clear Pterodactyl Panel Logs"
    echo " [14] Docker Cleanup"
    echo "------------------------------------------"
    echo " [15] Disk Analyzer"
    echo " [16] RAM Monitor"
    echo " [17] Service Monitor"
    echo " [18] Docker Monitor"
    echo "------------------------------------------"
    echo " [0] Exit"
    echo "=========================================="

    read -rp "Pilih menu: " CHOICE

    case "$CHOICE" in
        1) setup_swap 2 ;;
        2) setup_swap 4 ;;
        3) setup_swap 6 ;;
        4) setup_swap 8 ;;
        5) setup_swap 12 ;;
        6) setup_swap 16 ;;
        7) remove_swap ;;
        8) show_swap ;;
        9) clean_apt ;;
        10) clean_autoremove ;;
        11) clean_journal ;;
        12) clean_temp ;;
        13) clean_panel_logs ;;
        14) docker_clean ;;
        15) disk_analyzer ;;
        16) ram_monitor ;;
        17) service_monitor ;;
        18) docker_status ;;
        0) echo "Zero VPS Manager ditutup."; exit 0 ;;
        *) echo -e "${RED}Pilihan tidak valid!${NC}" ;;
    esac

    pause
done
