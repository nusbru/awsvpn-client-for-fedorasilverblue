#!/bin/bash
#
# aws-vpn-distrobox.sh
# Instala o AWS VPN Client dentro de um container distrobox (Ubuntu 24.04)
# para uso em Bluefin / Fedora Silverblue / Fedora Atomic Desktops.
#
# Requisitos no host: distrobox, podman (ou docker)
# Uso: ./aws-vpn-distrobox.sh [setup|start|stop|status|reset|uninstall]
#

set -euo pipefail

CONTAINER_NAME="aws-vpn"
DISTROBOX_HOME="$HOME/distrobox/${CONTAINER_NAME}"
IMAGE="docker.io/library/ubuntu:24.04"
SERVICE_BIN="/opt/awsvpnclient/Service/ACVC.GTK.Service"
CLIENT_BIN="/opt/awsvpnclient/AWS VPN Client"

# Directório onde o script vive (onde ficam os .ovpn e configs)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Caminho dentro do container onde o directório será montado
CONTAINER_CONFIG_DIR="/vpn-config"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[x]${NC} $1"; exit 1; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

check_deps() {
    command -v distrobox &>/dev/null || err "distrobox não encontrado. Instale com: rpm-ostree install distrobox"
    if ! command -v podman &>/dev/null && ! command -v docker &>/dev/null; then
        err "Nenhum container runtime encontrado (podman ou docker)."
    fi
}

container_exists() {
    sudo podman ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"
}

container_running() {
    sudo podman ps --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"
}

cexec() {
    sudo podman exec "$CONTAINER_NAME" "$@"
}

ensure_tun_device() {
    if [[ ! -c /dev/net/tun ]]; then
        warn "/dev/net/tun não encontrado. Criando..."
        sudo mkdir -p /dev/net
        sudo mknod /dev/net/tun c 10 200
        sudo chmod 0666 /dev/net/tun
    fi
}

# ---------------------------------------------------------------------------
# Gestão de DNS no HOST
# O distrobox rootful usa host networking, portanto o tun0 e as rotas VPN
# já ficam visíveis no host. O único problema é o DNS: o stub resolvectl
# do container escreve os DNS apenas no /etc/resolv.conf do container.
# Estas funções propagam o DNS da VPN para o host.
# ---------------------------------------------------------------------------

HOST_DNS_BACKUP="/tmp/.vpn-resolv-backup"

apply_host_dns() {
    local dns_file="${SCRIPT_DIR}/.vpn-dns-servers"
    local domain_file="${SCRIPT_DIR}/.vpn-dns-domains"

    if [[ ! -f "$dns_file" ]]; then
        warn "Ficheiro de DNS da VPN não encontrado. DNS não configurado no host."
        return 1
    fi

    local dns_servers
    dns_servers=$(cat "$dns_file" | tr '\n' ' ')

    if [[ -z "$dns_servers" ]]; then
        warn "Nenhum servidor DNS da VPN encontrado."
        return 1
    fi

    log "DNS da VPN detectado: $dns_servers"

    # Tenta usar resolvectl do host (systemd-resolved)
    if command -v resolvectl &>/dev/null && systemctl is-active systemd-resolved &>/dev/null 2>&1; then
        log "Aplicando DNS no host via resolvectl (interface: tun0)..."
        sudo resolvectl dns tun0 $dns_servers 2>/dev/null || true

        if [[ -f "$domain_file" ]]; then
            local domains
            domains=$(cat "$domain_file" | tr '\n' ' ')
            sudo resolvectl domain tun0 "~." $domains 2>/dev/null || true
            log "Domínios DNS configurados: $domains"
        else
            sudo resolvectl domain tun0 "~." 2>/dev/null || true
        fi

        log "DNS do host configurado via systemd-resolved."

    # Fallback: modifica /etc/resolv.conf directamente
    else
        log "systemd-resolved não disponível. Modificando /etc/resolv.conf directamente..."

        if [[ ! -f "$HOST_DNS_BACKUP" ]]; then
            sudo cp /etc/resolv.conf "$HOST_DNS_BACKUP"
            log "Backup de /etc/resolv.conf guardado em $HOST_DNS_BACKUP"
        fi

        local tmp_resolv
        tmp_resolv=$(mktemp)
        for dns in $dns_servers; do
            echo "nameserver $dns"
        done > "$tmp_resolv"
        grep "^nameserver" /etc/resolv.conf >> "$tmp_resolv" 2>/dev/null || true
        grep -v "^nameserver" /etc/resolv.conf >> "$tmp_resolv" 2>/dev/null || true
        sudo cp "$tmp_resolv" /etc/resolv.conf
        rm -f "$tmp_resolv"
        log "DNS do host configurado via /etc/resolv.conf."
    fi

    return 0
}

restore_host_dns() {
    log "Restaurando DNS do host..."

    rm -f "${SCRIPT_DIR}/.vpn-dns-servers" 2>/dev/null || true
    rm -f "${SCRIPT_DIR}/.vpn-dns-iface" 2>/dev/null || true
    rm -f "${SCRIPT_DIR}/.vpn-dns-domains" 2>/dev/null || true

    if command -v resolvectl &>/dev/null && systemctl is-active systemd-resolved &>/dev/null 2>&1; then
        sudo resolvectl revert tun0 2>/dev/null || true
        log "DNS revertido via systemd-resolved."
    fi

    if [[ -f "$HOST_DNS_BACKUP" ]]; then
        sudo cp "$HOST_DNS_BACKUP" /etc/resolv.conf
        sudo rm -f "$HOST_DNS_BACKUP"
        log "resolv.conf restaurado do backup."
    fi
}

ensure_container_running() {
    if ! container_exists; then
        return 1
    fi
    if ! container_running; then
        log "Iniciando container..."
        sudo podman start "$CONTAINER_NAME"
        sleep 2
    fi
    container_running || return 1
}

# Verifica que o exec entra realmente no Ubuntu (não no host)
verify_exec_in_container() {
    local os_id
    os_id=$(sudo podman exec "$CONTAINER_NAME" cat /etc/os-release 2>/dev/null | grep "^ID=" | head -1) || true
    if [[ "$os_id" != *"ubuntu"* ]]; then
        err "Falha ao executar comandos dentro do container. O container pode estar corrompido. Tente: $0 reset"
    fi
    log "Container verificado: Ubuntu detectado."
}

# ---------------------------------------------------------------------------
# Setup: cria container + instala AWS VPN Client
# ---------------------------------------------------------------------------

do_setup() {
    check_deps
    ensure_tun_device

    mkdir -p "$DISTROBOX_HOME"

    # ── 1. Criar container ──────────────────────────────────────────────
    if ! container_exists; then
        log "Criando container '$CONTAINER_NAME' (rootful, Ubuntu 24.04)..."

        distrobox create \
            --name "$CONTAINER_NAME" \
            --image "$IMAGE" \
            --root \
            --home "$DISTROBOX_HOME" \
            --additional-flags "\
                --privileged \
                --device=/dev/net/tun \
                --cap-add=NET_ADMIN \
                --cap-add=SYS_ADMIN \
                --volume /run/dbus/system_bus_socket:/run/dbus/system_bus_socket \
                --volume ${SCRIPT_DIR}:${CONTAINER_CONFIG_DIR}:z \
            " \
            --yes

        log "Container criado. Inicializando (primeira entrada do distrobox)..."
        if ! timeout 120 distrobox enter --root "$CONTAINER_NAME" -- bash -c "echo 'Distrobox inicializado.'"; then
            warn "Inicialização via distrobox enter falhou ou expirou."
            warn "A continuar com podman exec directo..."
        fi
    else
        log "Container '$CONTAINER_NAME' já existe."
    fi

    # Garante que está a correr
    ensure_container_running || err "Não foi possível iniciar o container."

    # Verifica que podman exec entra realmente no Ubuntu
    verify_exec_in_container

    # ── 2. Verificar se já está instalado ───────────────────────────────
    if cexec test -f "$SERVICE_BIN" 2>/dev/null; then
        log "AWS VPN Client já está instalado."
        return 0
    fi

    # ── 3. Instalar via podman cp + podman exec ─────────────────────────
    #    (evita problemas com distrobox enter que pode cair no host)
    log "Instalando AWS VPN Client dentro do container..."

    local install_script
    install_script=$(mktemp /tmp/awsvpn_install_XXXX.sh)

    cat > "$install_script" << 'INSTALL_EOF'
#!/bin/bash
set -e

export DEBIAN_FRONTEND=noninteractive

echo ">>> [1/5] Criando stubs para systemd..."

# systemctl stub
cat > /usr/local/bin/systemctl << 'STUBEOF'
#!/bin/bash
exit 0
STUBEOF
chmod +x /usr/local/bin/systemctl

# resolvectl stub — grava DNS no container E exporta para o host
cat > /usr/local/bin/resolvectl << 'RESOLVEOF'
#!/bin/bash
case "${1:-}" in
    dns)
        shift
        IFACE="${1:-}"
        shift
        if [[ $# -gt 0 ]]; then
            TMP=$(mktemp)
            for dns in "$@"; do
                echo "nameserver $dns"
            done > "$TMP"
            if [[ -f /etc/resolv.conf ]]; then
                grep -v "^nameserver" /etc/resolv.conf >> "$TMP" 2>/dev/null || true
            fi
            cat "$TMP" > /etc/resolv.conf
            rm -f "$TMP"

            # Exporta para o host via directório partilhado
            echo "$IFACE" > /vpn-config/.vpn-dns-iface
            printf '%s\n' "$@" > /vpn-config/.vpn-dns-servers
        fi
        ;;
    domain)
        shift
        IFACE="${1:-}"
        shift
        if [[ $# -gt 0 ]]; then
            printf '%s\n' "$@" > /vpn-config/.vpn-dns-domains
        fi
        ;;
esac
exit 0
RESOLVEOF
chmod +x /usr/local/bin/resolvectl

# Symlinks que o AWS VPN Client espera
ln -sf /usr/local/bin/resolvectl /usr/local/bin/systemd-resolve
ln -sf /usr/local/bin/resolvectl /usr/bin/systemd-resolve 2>/dev/null || true

# ip em /sbin - resolve o binário real para evitar symlink circular
IP_REAL=$(readlink -f "$(which ip 2>/dev/null)" 2>/dev/null || true)
if [[ -z "$IP_REAL" ]]; then
    # Procura manualmente
    for p in /usr/sbin/ip /usr/bin/ip /bin/ip; do
        if [[ -f "$p" && ! -L "$p" ]] || [[ -f "$(readlink -f "$p" 2>/dev/null)" ]]; then
            IP_REAL="$(readlink -f "$p")"
            break
        fi
    done
fi
# Remove symlink partido se existir
rm -f /sbin/ip 2>/dev/null || true
if [[ -n "$IP_REAL" && -f "$IP_REAL" && "$IP_REAL" != "/sbin/ip" ]]; then
    ln -sf "$IP_REAL" /sbin/ip
    echo "    /sbin/ip -> $IP_REAL"
elif [[ -f "/sbin/ip" ]]; then
    echo "    /sbin/ip já é o binário real"
else
    # Copia o binário directamente como fallback
    cp "$(which ip 2>/dev/null || echo /usr/sbin/ip)" /sbin/ip 2>/dev/null || true
    echo "    /sbin/ip copiado como fallback"
fi

echo ">>> [2/5] Actualizando apt..."
apt-get update -qq

echo ">>> [3/5] Instalando dependências..."
apt-get install -y --no-install-recommends \
    curl \
    ca-certificates \
    dbus-x11 \
    libgtk-3-0 \
    libnotify4 \
    libappindicator3-1 \
    iproute2 \
    iptables \
    iputils-ping \
    net-tools \
    procps

echo ">>> [4/5] Fazendo download do AWS VPN Client..."
curl -fSL -o /tmp/awsvpnclient.deb \
    https://d20adtppz83p9s.cloudfront.net/GTK/latest/awsvpnclient_amd64.deb

echo ">>> [5/5] Instalando .deb..."
dpkg -i /tmp/awsvpnclient.deb 2>&1 || true
apt-get install -f -y 2>/dev/null || true

rm -f /tmp/awsvpnclient.deb

if [[ -f "/opt/awsvpnclient/Service/ACVC.GTK.Service" ]]; then
    echo ""
    echo ">>> AWS VPN Client instalado com sucesso!"
else
    echo ">>> ERRO: binário do serviço não encontrado após instalação."
    exit 1
fi
INSTALL_EOF

    # Copia script para o container e executa
    sudo podman cp "$install_script" "${CONTAINER_NAME}:/tmp/awsvpn_install.sh"
    rm -f "$install_script"

    sudo podman exec "$CONTAINER_NAME" bash /tmp/awsvpn_install.sh
    cexec rm -f /tmp/awsvpn_install.sh 2>/dev/null || true

    log "Instalação concluída com sucesso!"
    log "Directório de configs montado: ${SCRIPT_DIR} → ${CONTAINER_CONFIG_DIR} (dentro do container)"
    log "Coloque os ficheiros .ovpn nesse directório e importe-os no cliente via ${CONTAINER_CONFIG_DIR}/"
}

# ---------------------------------------------------------------------------
# Start: inicia o serviço backend + GUI
# ---------------------------------------------------------------------------

do_start() {
    check_deps
    ensure_tun_device

    if ! container_exists; then
        err "Container '$CONTAINER_NAME' não existe. Execute primeiro: $0 setup"
    fi

    ensure_container_running || err "Não foi possível iniciar o container."

    if ! cexec test -f "$SERVICE_BIN" 2>/dev/null; then
        err "AWS VPN Client não instalado. Execute primeiro: $0 setup"
    fi

    # Mata processos anteriores
    cexec pkill -f "ACVC.GTK.Service" 2>/dev/null || true
    cexec pkill -f "AWS VPN Client" 2>/dev/null || true
    sleep 1

    # ── Inicia o serviço backend ─────────────────────────────────────────
    log "Iniciando serviço backend (ACVC.GTK.Service)..."
    sudo podman exec -d "$CONTAINER_NAME" \
        env DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
        "$SERVICE_BIN"
    sleep 2

    if ! cexec pgrep -f "ACVC.GTK.Service" &>/dev/null; then
        err "Falha ao iniciar o serviço backend. Veja logs com: sudo podman logs $CONTAINER_NAME"
    fi
    log "Serviço backend activo."

    # ── Variáveis de display ─────────────────────────────────────────────
    DISPLAY_ARGS=()

    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
        DISPLAY_ARGS+=(-e "WAYLAND_DISPLAY=${WAYLAND_DISPLAY}")
        DISPLAY_ARGS+=(-e "XDG_RUNTIME_DIR=/run/user/$(id -u)")
        log "Detectado Wayland ($WAYLAND_DISPLAY)"
    fi

    if [[ -n "${DISPLAY:-}" ]]; then
        DISPLAY_ARGS+=(-e "DISPLAY=${DISPLAY}")
        log "Detectado X11/XWayland (DISPLAY=$DISPLAY)"
    fi

    if [[ ${#DISPLAY_ARGS[@]} -eq 0 ]]; then
        warn "Nenhum display detectado. A GUI pode não funcionar."
        DISPLAY_ARGS+=(-e "DISPLAY=:0")
    fi

    if [[ -n "${XAUTHORITY:-}" ]]; then
        DISPLAY_ARGS+=(-e "XAUTHORITY=${XAUTHORITY}")
    fi

    # ── Monitoriza VPN e aplica DNS no host em background ──────────────
    (
        rm -f "${SCRIPT_DIR}/.vpn-dns-servers" 2>/dev/null || true

        for i in $(seq 1 60); do
            if ip link show tun0 &>/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/.vpn-dns-servers" ]]; then
                sleep 1
                apply_host_dns
                log "=== DNS configurado. Browser e pgAdmin devem funcionar agora. ==="
                break
            fi
            sleep 1
        done
    ) &
    DNS_MONITOR_PID=$!

    # ── Abre a GUI ───────────────────────────────────────────────────────
    log "Abrindo AWS VPN Client GUI..."
    log "Configs disponíveis em: ${CONTAINER_CONFIG_DIR}/ (dentro do container)"
    log "(Feche a janela para terminar a sessão)"

    sudo podman exec \
        "${DISPLAY_ARGS[@]}" \
        -e "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1" \
        "$CONTAINER_NAME" \
        "$CLIENT_BIN" 2>&1 || true

    kill "$DNS_MONITOR_PID" 2>/dev/null || true

    log "GUI fechada. Restaurando DNS e parando serviço backend..."
    restore_host_dns
    do_stop_quiet
    log "Sessão terminada."
}

# ---------------------------------------------------------------------------
# Stop
# ---------------------------------------------------------------------------

do_stop_quiet() {
    if container_running; then
        cexec pkill -f "ACVC.GTK.Service" 2>/dev/null || true
        cexec pkill -f "AWS VPN Client" 2>/dev/null || true
    fi
}

do_stop() {
    check_deps
    if ! container_exists; then
        warn "Container '$CONTAINER_NAME' não existe."
        return 0
    fi
    if ! container_running; then
        warn "Container '$CONTAINER_NAME' não está a correr."
        return 0
    fi
    log "Parando processos AWS VPN Client..."
    do_stop_quiet
    restore_host_dns
    log "Serviços parados e DNS restaurado."
}

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------

do_status() {
    check_deps
    echo ""
    echo "=== AWS VPN Client - Status ==="
    echo ""

    if ! container_exists; then
        echo "  Container:  NÃO EXISTE (execute: $0 setup)"
        return
    fi

    if container_running; then
        echo "  Container:  RODANDO"
    else
        echo "  Container:  PARADO"
        return
    fi

    if cexec test -f "$SERVICE_BIN" 2>/dev/null; then
        echo "  Instalação: OK"
    else
        echo "  Instalação: NÃO INSTALADO (execute: $0 setup)"
        return
    fi

    if cexec pgrep -f "ACVC.GTK.Service" &>/dev/null; then
        echo "  Backend:    ACTIVO"
    else
        echo "  Backend:    INACTIVO"
    fi

    if cexec pgrep -f "AWS VPN Client" &>/dev/null; then
        echo "  GUI:        ACTIVA"
    else
        echo "  GUI:        INACTIVA"
    fi

    if ip link show tun0 &>/dev/null 2>&1; then
        echo "  VPN (tun0): CONECTADA"
        if [[ -f "${SCRIPT_DIR}/.vpn-dns-servers" ]]; then
            local dns_list
            dns_list=$(cat "${SCRIPT_DIR}/.vpn-dns-servers" | tr '\n' ' ')
            echo "  VPN DNS:    $dns_list"
        fi
        if command -v resolvectl &>/dev/null; then
            local host_dns
            host_dns=$(resolvectl dns tun0 2>/dev/null | sed 's/.*: //' || echo "não configurado")
            echo "  Host DNS:   $host_dns"
        fi
    else
        echo "  VPN (tun0): DESCONECTADA"
    fi

    echo ""
    echo "  Config dir (host):      $SCRIPT_DIR"
    echo "  Config dir (container): $CONTAINER_CONFIG_DIR"
    echo ""
}

# ---------------------------------------------------------------------------
# Reset: remove o container e recria do zero
# ---------------------------------------------------------------------------

do_reset() {
    check_deps
    warn "Isto vai remover o container '$CONTAINER_NAME' e recriá-lo do zero."
    read -rp "Continuar? (s/N): " confirm
    if [[ "$confirm" != "s" && "$confirm" != "S" ]]; then
        log "Cancelado."
        return 0
    fi

    do_stop_quiet 2>/dev/null || true

    if container_exists; then
        log "Removendo container antigo..."
        sudo podman stop "$CONTAINER_NAME" 2>/dev/null || true
        distrobox rm --root "$CONTAINER_NAME" --force 2>/dev/null || \
            sudo podman rm -f "$CONTAINER_NAME" 2>/dev/null || true
        sleep 1
    fi

    log "Recriando container e reinstalando..."
    do_setup
}

# ---------------------------------------------------------------------------
# Uninstall: remove tudo
# ---------------------------------------------------------------------------

do_uninstall() {
    check_deps
    echo ""
    warn "Isto vai remover o container '$CONTAINER_NAME' e todos os dados."
    read -rp "Tem certeza? (s/N): " confirm
    if [[ "$confirm" != "s" && "$confirm" != "S" ]]; then
        log "Cancelado."
        return 0
    fi

    do_stop_quiet 2>/dev/null || true

    if container_exists; then
        log "Removendo container..."
        sudo podman stop "$CONTAINER_NAME" 2>/dev/null || true
        distrobox rm --root "$CONTAINER_NAME" --force 2>/dev/null || \
            sudo podman rm -f "$CONTAINER_NAME" 2>/dev/null || true
    fi

    if [[ -d "$DISTROBOX_HOME" ]]; then
        read -rp "Remover dados em $DISTROBOX_HOME? (s/N): " confirm2
        if [[ "$confirm2" == "s" || "$confirm2" == "S" ]]; then
            sudo rm -rf "$DISTROBOX_HOME"
            log "Dados removidos."
        fi
    fi

    log "Desinstalação concluída."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

usage() {
    echo ""
    echo "Uso: $0 <comando>"
    echo ""
    echo "Comandos:"
    echo "  setup      Cria o container e instala o AWS VPN Client"
    echo "  start      Inicia o serviço backend e abre a GUI"
    echo "  stop       Para o serviço backend e a GUI"
    echo "  status     Mostra o estado actual"
    echo "  reset      Remove e recria o container do zero"
    echo "  uninstall  Remove o container e os dados"
    echo ""
}

case "${1:-}" in
    setup)     do_setup ;;
    start)     do_start ;;
    stop)      do_stop ;;
    status)    do_status ;;
    reset)     do_reset ;;
    uninstall) do_uninstall ;;
    *)         usage ;;
esac
