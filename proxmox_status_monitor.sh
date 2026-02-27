#!/bin/bash

# --- CONFIGURATION ---
# Charge le fichier de config s'il existe, sinon utilise les valeurs par défaut
CONF_FILE="/etc/proxmox_status_monitor.conf"
if [ -f "$CONF_FILE" ]; then
    source "$CONF_FILE"
else
    # Configuration par défaut
    BROKER_IP="192.168.1.10"
    MQTT_USER="ton_user"
    MQTT_PASS="ton_password"
    INTERFACE="enp3s0"
    THERMAL_ZONE="/sys/class/thermal/thermal_zone0/temp"
    TARGET_VMIDS=(100 101 102 105 200 201 202 300 400) # Tes 9 VMs ici
    TRAFFIC_SENSITIVITY=500  # Plus c'est haut, moins les barres bougent vite
    KEEP_ALIVE_INTERVAL=300  # Force l'envoi toutes les 5 min
fi

# --- VARIABLES D'ÉTAT ---
LAST_TEMP=0
LAST_RX=0; LAST_TX=0
LAST_VM_JSON=""
LAST_VM_CHECK=0
LAST_KEEP_ALIVE=0

# --- FONCTIONS ---
abs() { echo $(( $1 < 0 ? -$1 : $1 )); }

publish_mqtt() {
    mosquitto_pub -h "$BROKER_IP" -u "$MQTT_USER" -P "$MQTT_PASS" -t "$1" -m "$2" -r
}

echo "Démarrage du monitoring Proxmox vers MQTT..."

while true; do
    NOW=$(date +%s)
    FORCE_SEND=false

    # 1. TEMPÉRATURE
    TEMP_RAW=$(cat "$THERMAL_ZONE")
    TEMP=$(( TEMP_RAW / 1000 ))

    # 2. TRAFIC RÉSEAU (RX/TX séparés)
    RX_START=$(cat /sys/class/net/"$INTERFACE"/statistics/rx_bytes)
    TX_START=$(cat /sys/class/net/"$INTERFACE"/statistics/tx_bytes)
    sleep 1 # Intervalle de mesure
    RX_END=$(cat /sys/class/net/"$INTERFACE"/statistics/rx_bytes)
    TX_END=$(cat /sys/class/net/"$INTERFACE"/statistics/tx_bytes)

    # Calcul des Kbps (approximatif) mis à l'échelle 0-100
    RX_LEVEL=$(( (RX_END - RX_START) / 1024 / TRAFFIC_SENSITIVITY ))
    TX_LEVEL=$(( (TX_END - TX_START) / 1024 / TRAFFIC_SENSITIVITY ))
    [ $RX_LEVEL -gt 100 ] && RX_LEVEL=100
    [ $TX_LEVEL -gt 100 ] && TX_LEVEL=100

    # 3. ÉTAT DES VMS (Toutes les 60s)
    if (( NOW - LAST_VM_CHECK >= 60 )); then
        RESOURCES=$(pvesh get /cluster/resources --type vm --output-format json)
        # On génère un tableau qui fait exactement la taille de TARGET_VMIDS
        VM_JSON=$(echo "$RESOURCES" | jq -c --argjson targets "$(printf '%s\n' "${TARGET_VMIDS[@]}" | jq -R . | jq -s .)" '
          $targets | map( . as $t | if (([$d[] | select(.vmid == ($t|tonumber) and .status == "running")] | length) > 0) then 1 else 0 end )
        ' --argjson d "$RESOURCES")
        LAST_VM_CHECK=$NOW
    fi

    # 4. GESTION DU KEEP-ALIVE (Vérification toutes les 5min)
    if (( NOW - LAST_KEEP_ALIVE >= KEEP_ALIVE_INTERVAL )); then
        FORCE_SEND=true
        LAST_KEEP_ALIVE=$NOW
    fi

    # 5. PUBLICATION MQTT SI CHANGEMENT OU FORCE_SEND
    # VMs
    if [ "$VM_JSON" != "$LAST_VM_JSON" ] || [ "$FORCE_SEND" = true ]; then
        publish_mqtt "proxmox_monitor/system/vms" "$VM_JSON"
        LAST_VM_JSON="$VM_JSON"
    fi

    # Température (Seuil de 1 degré pour éviter le spam)
    if [ $(abs $(( TEMP - LAST_TEMP ))) -ge 1 ] || [ "$FORCE_SEND" = true ]; then
        publish_mqtt "proxmox_monitor/system/temp" "$TEMP"
        LAST_TEMP=$TEMP
    fi

    # Réseau RX
    if [ "$RX_LEVEL" -ne "$LAST_RX" ] || [ "$FORCE_SEND" = true ]; then
        publish_mqtt "proxmox_monitor/network/rx" "$RX_LEVEL"
        LAST_RX=$RX_LEVEL
    fi

    # Réseau TX
    if [ "$TX_LEVEL" -ne "$LAST_TX" ] || [ "$FORCE_SEND" = true ]; then
        publish_mqtt "proxmox_monitor/network/tx" "$TX_LEVEL"
        LAST_TX=$TX_LEVEL
    fi

done
