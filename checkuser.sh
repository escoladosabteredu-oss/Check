#!/bin/bash

get_arch() {
    case "$(uname -m)" in
        x86_64 | x64 | amd64 ) echo 'amd64' ;;
        armv8 | arm64 | aarch64 ) echo 'arm64' ;;
        * ) echo 'unsupported' ;;
    esac
}

check_url_access() {
    local test_url=$1
    echo -e "\n🔍 Testando acesso externo a: $test_url"

    if curl -s --max-time 10 "$test_url" >/dev/null; then
        echo -e "\e[1;32m✅ A URL está acessível externamente.\e[0m"
        return
    fi

    echo -e "\e[1;31m❌ Não foi possível acessar a URL externamente.\e[0m"
    echo -ne "\e[1;33mDeseja abrir a porta no iptables automaticamente? [s/N]: \e[0m"
    read answer

    if [[ "$answer" =~ ^[Ss]$ ]]; then
        local port=$(echo "$test_url" | grep -oE ':[0-9]+' | tr -d ':')
        sudo iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
        sudo iptables-save > /etc/iptables.rules
        echo -e "\e[1;32m✔ Porta $port liberada no iptables.\e[0m"
        return
    fi

    echo -e "\e[1;33m⚠ Porta não foi aberta. Faça isso manualmente se necessário.\e[0m"
}

get_latest_release() {
    local repo="DTunnel0/CheckUser-Go"
    local tag=""

    # Tenta sem autenticação primeiro
    local response
    response=$(curl -s --max-time 10 "https://api.github.com/repos/$repo/releases/latest")

    # Verifica se foi rate limited ou erro
    if echo "$response" | grep -q '"tag_name"'; then
        tag=$(echo "$response" | grep '"tag_name"' | head -1 | cut -d'"' -f4)
    fi

    # Fallback: pega via redirect da URL /releases/latest (sem API)
    if [[ -z "$tag" ]]; then
        echo -e "\e[1;33m⚠ API do GitHub retornou erro (possível rate limit). Tentando fallback...\e[0m" >&2
        tag=$(curl -s --max-time 10 -I "https://github.com/$repo/releases/latest" \
            | grep -i "^location:" \
            | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' \
            | head -1)
    fi

    if [[ -z "$tag" ]]; then
        echo -e "\e[1;31m❌ Não foi possível obter a versão mais recente do CheckUser.\e[0m" >&2
        return 1
    fi

    echo "$tag"
}

get_public_ip() {
    local ip=""

    # Tenta múltiplas fontes de IP público
    for source in \
        "https://ipv4.icanhazip.com" \
        "https://api4.ipify.org" \
        "https://checkip.amazonaws.com"; do
        ip=$(curl -s --max-time 5 "$source" | tr -d '[:space:]')
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done

    echo -e "\e[1;31m❌ Não foi possível obter o IP público.\e[0m" >&2
    return 1
}

get_dtunnel_domain() {
    local addr=$1
    local response=""
    local url=""

    response=$(curl -s --max-time 10 \
        -X POST \
        -H "Content-Type: application/json" \
        --data '{"content": "'"$addr"'", "proxied": true}' \
        "https://dns.dtunnel.com.br/api/v1/dns/create")

    # Debug: mostra o JSON bruto para facilitar diagnóstico
    if [[ -z "$response" ]]; then
        echo -e "\e[1;33m⚠ API de DNS não respondeu.\e[0m" >&2
        return 1
    fi

    # Tenta extrair o domínio de múltiplas chaves possíveis: "domain", "url", "hostname"
    url=$(echo "$response" | grep -oP '"domain"\s*:\s*"\K[^"]+' 2>/dev/null)

    if [[ -z "$url" ]]; then
        url=$(echo "$response" | grep -oP '"url"\s*:\s*"\K[^"]+' 2>/dev/null)
    fi

    if [[ -z "$url" ]]; then
        url=$(echo "$response" | grep -oP '"hostname"\s*:\s*"\K[^"]+' 2>/dev/null)
    fi

    if [[ -z "$url" ]]; then
        echo -e "\e[1;33m⚠ Resposta da API de DNS: $response\e[0m" >&2
        return 1
    fi

    echo "$url"
}

install_checkuser() {
    local arch
    arch=$(get_arch)

    if [ "$arch" = "unsupported" ]; then
        echo -e "\e[1;31mArquitetura de CPU não suportada!\e[0m"
        return 1
    fi

    echo "🔎 Buscando versão mais recente..."
    local latest_release
    latest_release=$(get_latest_release)
    if [[ $? -ne 0 ]]; then
        echo -e "\nPressione Enter para continuar..."
        read
        return 1
    fi
    echo -e "\e[1;32m✔ Versão encontrada: $latest_release\e[0m"

    local name="checkuser-linux-$arch"
    local download_url="https://github.com/DTunnel0/CheckUser-Go/releases/download/$latest_release/$name"

    echo "⬇️  Baixando $name ($latest_release)..."
    if ! wget -q --show-progress "$download_url" -O /usr/local/bin/checkuser; then
        echo -e "\e[1;31m❌ Falha no download. Verifique a URL: $download_url\e[0m"
        echo -e "\nPressione Enter para continuar..."
        read
        return 1
    fi
    chmod +x /usr/local/bin/checkuser

    echo "🌐 Obtendo IP público..."
    local addr
    addr=$(get_public_ip)
    if [[ $? -ne 0 ]]; then
        echo -e "\nPressione Enter para continuar..."
        read
        return 1
    fi
    echo -e "\e[1;32m✔ IP público: $addr\e[0m"

    echo "🔗 Criando domínio DNS..."
    local url
    url=$(get_dtunnel_domain "$addr")

    local port="2052"
    local sslEnabled=""
    local final_url="http://$addr:$port"

    if [[ -n "$url" ]]; then
        port="2053"
        sslEnabled="--ssl"
        final_url="https://$url:$port"
        echo -e "\e[1;32m✔ Domínio criado: $url\e[0m"
    else
        echo -e "\e[1;33m⚠ Sem domínio DNS. Usando IP direto (sem SSL).\e[0m"
    fi

    if systemctl is-active --quiet checkuser; then
        echo "🛑 Parando serviço checkuser existente..."
        systemctl stop checkuser
        systemctl disable checkuser
        rm -f /etc/systemd/system/checkuser.service
        systemctl daemon-reload
    fi

    cat << EOF | tee /etc/systemd/system/checkuser.service > /dev/null
[Unit]
Description=CheckUser Service
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/checkuser --start --port $port $sslEnabled
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload &>/dev/null
    systemctl start checkuser &>/dev/null
    systemctl enable checkuser &>/dev/null

    # Verifica se o serviço subiu corretamente
    sleep 2
    if systemctl is-active --quiet checkuser; then
        echo -e "\n\e[1;32m✅ CheckUser instalado e rodando com sucesso!\e[0m"
    else
        echo -e "\n\e[1;31m❌ Serviço não iniciou. Verifique com: journalctl -u checkuser -n 30\e[0m"
    fi

    echo -e "\e[1;34m🌐 URL: \e[1;36m$final_url\e[0m"

    check_url_access "$final_url"

    echo -e "\nPressione Enter para continuar..."
    read
}

reinstall_checkuser() {
    echo "♻️  Reinstalando CheckUser..."
    systemctl stop checkuser &>/dev/null
    systemctl disable checkuser &>/dev/null
    rm -f /usr/local/bin/checkuser /etc/systemd/system/checkuser.service
    systemctl daemon-reload &>/dev/null
    install_checkuser
}

uninstall_checkuser() {
    echo "🧹 Desinstalando CheckUser..."
    systemctl stop checkuser &>/dev/null
    systemctl disable checkuser &>/dev/null
    rm -f /usr/local/bin/checkuser /etc/systemd/system/checkuser.service
    systemctl daemon-reload &>/dev/null
    echo -e "\e[1;31m✔ CheckUser removido.\e[0m"
    echo -e "\nPressione Enter para continuar..."
    read
}

show_status() {
    echo -e "\n📊 Status do serviço:"
    if systemctl is-active --quiet checkuser; then
        echo -e "\e[1;32m● checkuser está RODANDO\e[0m"
        systemctl status checkuser --no-pager -l | tail -10
    else
        echo -e "\e[1;31m● checkuser está PARADO\e[0m"
    fi
    echo -e "\nPressione Enter para continuar..."
    read
}

main() {
    clear
    echo '---------------------------------'
    echo -ne '     \e[1;33mCHECKUSER\e[0m'
    if [[ -x /usr/local/bin/checkuser ]]; then
        local ver
        ver=$(/usr/local/bin/checkuser --version 2>/dev/null | awk '{print $2}')
        echo -e " \e[1;32mv${ver}\e[0m"
    else
        echo -e ' \e[1;31m[DESINSTALADO]\e[0m'
    fi
    echo '---------------------------------'
    echo -e '\e[1;32m[01] - \e[1;31mINSTALAR CHECKUSER\e[0m'
    echo -e '\e[1;32m[02] - \e[1;31mREINSTALAR CHECKUSER\e[0m'
    echo -e '\e[1;32m[03] - \e[1;31mDESINSTALAR CHECKUSER\e[0m'
    echo -e '\e[1;32m[04] - \e[1;31mVER STATUS DO SERVIÇO\e[0m'
    echo -e '\e[1;32m[00] - \e[1;31mSAIR\e[0m'
    echo '---------------------------------'
    echo -ne '\e[1;32mEscolha uma opção: \e[0m'
    read option

    case $option in
        1) install_checkuser; main ;;
        2) reinstall_checkuser; main ;;
        3) uninstall_checkuser; main ;;
        4) show_status; main ;;
        0) echo "Saindo." ;;
        *) echo -e "\e[1;31mOpção inválida. Tente novamente.\e[0m"; read; main ;;
    esac
}

main
