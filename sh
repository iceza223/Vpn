#!/usr/bin/env bash
set -Eeuo pipefail

แสดงเมนู() {
  clear
  echo "=================================="
  echo "        เมนูติดตั้ง VPN"
  echo "=================================="
  echo "1) ติดตั้ง WireGuard"
  echo "2) ติดตั้งและตั้งค่า OpenVPN Server"
  echo "3) เพิ่มผู้ใช้งาน OpenVPN (Add Client)"
  echo "4) เพิกถอน/ลบผู้ใช้งาน OpenVPN"
  echo "5) แสดงผู้ใช้งาน OpenVPN ที่เชื่อมต่ออยู่"
  echo "6) ตรวจสอบสถานะบริการ"
  echo "7) ออกจากโปรแกรม"
  echo "=================================="
}

ตรวจสอบระบบที่รองรับ() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "กรุณาเรียกใช้ด้วยสิทธิ์ผู้ดูแลระบบ เช่น sudo bash $0"
    return 1
  fi

  if [[ ! -r /etc/os-release ]]; then
    echo "ไม่สามารถตรวจสอบระบบปฏิบัติการได้"
    return 1
  fi

  . /etc/os-release
  if [[ "${ID:-}" != "ubuntu" && "${ID:-}" != "debian" ]]; then
    echo "สคริปต์นี้รองรับเฉพาะ Ubuntu และ Debian"
    return 1
  fi
}

ติดตั้ง_wireguard() {
  ตรวจสอบระบบที่รองรับ || return 1
  echo "กำลังปรับปรุงรายการแพ็กเกจ..."
  apt-get update
  echo "กำลังติดตั้ง WireGuard..."
  apt-get install -y wireguard
  echo "ติดตั้ง WireGuard เรียบร้อยแล้ว"
  echo "หมายเหตุ: ยังไม่ได้สร้างการตั้งค่าเซิร์ฟเวอร์หรือเปิดพอร์ตไฟร์วอลล์"
}

ติดตั้ง_openvpn() {
  ตรวจสอบระบบที่รองรับ || return 1

  local easy_rsa_bin="/usr/share/easy-rsa/easyrsa"
  local pki_dir="/etc/openvpn/easy-rsa/pki"
  local server_dir="/etc/openvpn/server"
  local wan_if vpn_port

  if [[ -e "$pki_dir" || -e "$server_dir/server.conf" ]]; then
    echo "พบการตั้งค่า OpenVPN หรือ PKI เดิมแล้ว เพื่อป้องกันการเขียนทับจะหยุดการติดตั้ง"
    echo "ตรวจสอบข้อมูลเดิมก่อนดำเนินการต่อด้วยตนเอง"
    return 1
  fi

  echo "กำลังปรับปรุงรายการแพ็กเกจและติดตั้ง OpenVPN/Easy-RSA..."
  apt-get update
  apt-get install -y openvpn easy-rsa iptables

  if [[ ! -x "$easy_rsa_bin" ]]; then
    echo "ไม่พบคำสั่ง Easy-RSA ที่ $easy_rsa_bin"
    return 1
  fi

  wan_if="$(ip -o -4 route show to default | awk 'NR == 1 {print $5}')"
  if [[ -z "$wan_if" ]]; then
    echo "ตรวจหาอินเทอร์เฟซเครือข่ายเริ่มต้นไม่สำเร็จ"
    return 1
  fi

  read -r -p "พอร์ต UDP สำหรับ OpenVPN [1194]: " vpn_port
  vpn_port="${vpn_port:-1194}"
  if ! [[ "$vpn_port" =~ ^[0-9]+$ ]] || (( vpn_port < 1 || vpn_port > 65535 )); then
    echo "หมายเลขพอร์ตไม่ถูกต้อง"
    return 1
  fi

  install -d -m 700 "$(dirname "$pki_dir")" "$server_dir"
  export EASYRSA_PKI="$pki_dir"
  export EASYRSA_REQ_CN="VPN Root CA"

  echo "กำลังสร้างโครงสร้าง PKI และ CA (ระบบจะขอให้ตั้งรหัสผ่าน CA)"
  "$easy_rsa_bin" init-pki
  "$easy_rsa_bin" build-ca

  echo "กำลังสร้างกุญแจและใบรับรองเซิร์ฟเวอร์..."
  EASYRSA_REQ_CN="server" "$easy_rsa_bin" gen-req server nopass
  "$easy_rsa_bin" sign-req server server
  "$easy_rsa_bin" gen-dh
  "$easy_rsa_bin" gen-crl

  echo "กำลังสร้างกุญแจป้องกันช่องทาง TLS..."
  openvpn --genkey secret "$server_dir/ta.key"

  install -m 644 "$pki_dir/ca.crt" "$server_dir/ca.crt"
  install -m 644 "$pki_dir/issued/server.crt" "$server_dir/server.crt"
  install -m 600 "$pki_dir/private/server.key" "$server_dir/server.key"
  install -m 644 "$pki_dir/dh.pem" "$server_dir/dh.pem"
  install -m 644 "$pki_dir/crl.pem" "$server_dir/crl.pem"

  cat >"$server_dir/server.conf" <<EOF
port $vpn_port
proto udp4
dev tun
user nobody
group nogroup
persist-key
persist-tun

ca $server_dir/ca.crt
cert $server_dir/server.crt
key $server_dir/server.key
dh $server_dir/dh.pem
tls-crypt $server_dir/ta.key
crl-verify $server_dir/crl.pem

topology subnet
server 10.8.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 1.0.0.1"
keepalive 10 120

# ใช้การเข้ารหัส AEAD และอนุญาตการเจรจาอัลกอริทึมกับไคลเอนต์รุ่นใหม่
cipher AES-256-GCM
auth SHA256
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
tls-version-min 1.2

explicit-exit-notify 1
status /var/log/openvpn/status.log 10
status-version 2
verb 3

# NAT เพื่อให้ไคลเอนต์ส่งทราฟฟิกออกอินเทอร์เน็ตผ่านเซิร์ฟเวอร์
script-security 2
up /etc/openvpn/server/nat-up.sh
down /etc/openvpn/server/nat-down.sh
EOF

  cat >"$server_dir/nat-up.sh" <<EOF
#!/usr/bin/env bash
set -e
iptables -w -t nat -A POSTROUTING -s 10.8.0.0/24 -o $wan_if -j MASQUERADE
iptables -w -A FORWARD -i tun0 -o $wan_if -j ACCEPT
iptables -w -A FORWARD -i $wan_if -o tun0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
EOF

  cat >"$server_dir/nat-down.sh" <<EOF
#!/usr/bin/env bash
iptables -w -t nat -D POSTROUTING -s 10.8.0.0/24 -o $wan_if -j MASQUERADE || true
iptables -w -D FORWARD -i tun0 -o $wan_if -j ACCEPT || true
iptables -w -D FORWARD -i $wan_if -o tun0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || true
EOF

  chmod 700 "$server_dir/nat-up.sh" "$server_dir/nat-down.sh"
  chmod 600 "$server_dir/server.key" "$server_dir/ta.key"
  chmod 644 "$server_dir/server.conf" "$server_dir/ca.crt" "$server_dir/server.crt" "$server_dir/dh.pem"

  cat >/etc/sysctl.d/99-openvpn-forward.conf <<'EOF'
net.ipv4.ip_forward=1
EOF
  sysctl --system >/dev/null

  install -d -m 755 /var/log/openvpn
  systemctl enable --now openvpn-server@server

  echo
  echo "ตั้งค่า OpenVPN Server เสร็จแล้ว"
  echo "ไฟล์ตั้งค่า: $server_dir/server.conf"
  echo "ไฟล์ PKI และกุญแจ CA: $pki_dir"
  echo "พอร์ตที่ใช้: UDP $vpn_port"
  echo "อินเทอร์เฟซขาออก: $wan_if"
  echo "ต้องเปิด UDP $vpn_port ในไฟร์วอลล์ของระบบและผู้ให้บริการคลาวด์ด้วย"
  echo "กุญแจ CA และ server.key เป็นข้อมูลลับ ห้ามเผยแพร่หรือส่งให้ผู้ใช้ VPN"
  echo "การติดตั้งนี้ยังไม่ได้สร้างไฟล์กำหนดค่าสำหรับไคลเอนต์"
}

เพิ่มไคลเอนต์_openvpn() {
  ตรวจสอบระบบที่รองรับ || return 1

  local easy_rsa_bin="/usr/share/easy-rsa/easyrsa"
  local pki_dir="/etc/openvpn/easy-rsa/pki"
  local server_dir="/etc/openvpn/server"
  local client_dir="/root/openvpn-clients"
  local client_name endpoint vpn_port คำตอบ

  if [[ ! -d "$pki_dir" || ! -f "$server_dir/server.conf" ]]; then
    echo "ยังไม่พบการตั้งค่า OpenVPN Server กรุณาติดตั้งและตั้งค่าก่อน"
    return 1
  fi

  read -r -p "ชื่อผู้ใช้งานใหม่ (อังกฤษ/ตัวเลข/_/-): " client_name
  if ! [[ "$client_name" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]; then
    echo "ชื่อไม่ถูกต้อง ใช้ตัวอักษรอังกฤษ ตัวเลข _ หรือ - ได้ไม่เกิน 32 ตัว"
    return 1
  fi
  if [[ -e "$pki_dir/issued/$client_name.crt" || -e "$client_dir/$client_name.ovpn" ]]; then
    echo "พบใบรับรองหรือโปรไฟล์ชื่อนี้อยู่แล้ว จะไม่เขียนทับ"
    return 1
  fi

  endpoint="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ -z "$endpoint" ]]; then
    read -r -p "กรอก IP สาธารณะหรือชื่อโดเมนของเซิร์ฟเวอร์: " endpoint
  else
    read -r -p "IP/โดเมนเซิร์ฟเวอร์ [$endpoint]: " คำตอบ
    endpoint="${คำตอบ:-$endpoint}"
  fi
  if [[ -z "$endpoint" ]] || [[ "$endpoint" == *[[:space:]]* ]] || [[ "$endpoint" == *\"* ]]; then
    echo "IP หรือชื่อโดเมนไม่ถูกต้อง"
    return 1
  fi

  vpn_port="$(awk '$1 == "port" {print $2; exit}' "$server_dir/server.conf")"
  if [[ -z "$vpn_port" ]]; then
    echo "อ่านพอร์ตจาก server.conf ไม่สำเร็จ"
    return 1
  fi

  export EASYRSA_PKI="$pki_dir"
  echo "กำลังสร้างกุญแจและใบรับรองสำหรับ $client_name..."
  EASYRSA_REQ_CN="$client_name" "$easy_rsa_bin" gen-req "$client_name" nopass
  "$easy_rsa_bin" sign-req client "$client_name"

  install -d -m 700 "$client_dir"
  cat >"$client_dir/$client_name.ovpn" <<EOF
client
dev tun
proto udp4
remote $endpoint $vpn_port
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
auth SHA256
cipher AES-256-GCM
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
tls-version-min 1.2
verb 3

<ca>
$(cat "$pki_dir/ca.crt")
</ca>
<cert>
$(sed -ne '/BEGIN CERTIFICATE/,$p' "$pki_dir/issued/$client_name.crt")
</cert>
<key>
$(cat "$pki_dir/private/$client_name.key")
</key>
<tls-crypt>
$(cat "$server_dir/ta.key")
</tls-crypt>
EOF
  chmod 600 "$client_dir/$client_name.ovpn"

  echo "สร้างไคลเอนต์เรียบร้อยแล้ว: $client_dir/$client_name.ovpn"
  echo "ไฟล์นี้มีกุญแจส่วนตัว ห้ามส่งผ่านช่องทางสาธารณะหรือแชร์กับผู้อื่น"
}

เพิกถอน_ไคลเอนต์_openvpn() {
  ตรวจสอบระบบที่รองรับ || return 1

  local easy_rsa_bin="/usr/share/easy-rsa/easyrsa"
  local pki_dir="/etc/openvpn/easy-rsa/pki"
  local server_dir="/etc/openvpn/server"
  local client_dir="/root/openvpn-clients"
  local client_name ยืนยัน

  if [[ ! -d "$pki_dir" || ! -f "$server_dir/server.conf" ]]; then
    echo "ยังไม่พบการตั้งค่า OpenVPN Server"
    return 1
  fi

  read -r -p "ชื่อผู้ใช้งานที่จะเพิกถอน: " client_name
  if ! [[ "$client_name" =~ ^[a-zA-Z0-9_-]{1,32}$ ]] || [[ ! -f "$pki_dir/issued/$client_name.crt" ]]; then
    echo "ไม่พบใบรับรองของผู้ใช้งานชื่อนี้"
    return 1
  fi

  echo "การเพิกถอนจะปฏิเสธการเชื่อมต่อครั้งต่อไปของใบรับรองนี้"
  read -r -p "พิมพ์ REVOKE เพื่อยืนยันการเพิกถอน $client_name: " ยืนยัน
  if [[ "$ยืนยัน" != "REVOKE" ]]; then
    echo "ยกเลิกการเพิกถอน"
    return 0
  fi

  export EASYRSA_PKI="$pki_dir"
  "$easy_rsa_bin" revoke "$client_name"
  "$easy_rsa_bin" gen-crl
  install -m 644 "$pki_dir/crl.pem" "$server_dir/crl.pem"
  if systemctl is-active --quiet openvpn-server@server; then
    systemctl restart openvpn-server@server
  fi
  rm -f -- "$client_dir/$client_name.ovpn"

  echo "เพิกถอนใบรับรองและอัปเดต CRL แล้ว"
  echo "ลบโปรไฟล์ในเครื่องเซิร์ฟเวอร์แล้ว แต่ไม่สามารถลบสำเนาที่ผู้ใช้ดาวน์โหลดไปก่อนหน้านี้ได้"
}

แสดงไคลเอนต์ที่ออนไลน์() {
  ตรวจสอบระบบที่รองรับ || return 1
  local status_file="/var/log/openvpn/status.log"

  if ! systemctl is-active --quiet openvpn-server@server; then
    echo "บริการ OpenVPN Server ยังไม่ทำงาน จึงไม่มีรายการเชื่อมต่อให้แสดง"
    return 0
  fi
  if [[ ! -r "$status_file" ]]; then
    echo "ยังไม่พบไฟล์สถานะ: $status_file"
    echo "ตรวจสอบบรรทัด status ใน /etc/openvpn/server/server.conf"
    return 1
  fi

  echo "รายชื่อไคลเอนต์ที่เชื่อมต่ออยู่ในขณะนี้:"
  awk -F '\t' '
    $1 == "CLIENT_LIST" {
      printf "ชื่อ: %s | ที่อยู่: %s | รับ: %s ไบต์ | ส่ง: %s ไบต์ | เชื่อมต่อตั้งแต่: %s\n", $2, $3, $6, $7, $8
      count++
    }
    END {
      if (count == 0) print "ไม่มีไคลเอนต์เชื่อมต่ออยู่ในขณะนี้"
    }
  ' "$status_file"
}

ตรวจสอบสถานะ() {
  if command -v wg >/dev/null 2>&1; then
    echo "ติดตั้งคำสั่ง WireGuard แล้ว"
    wg --version
  else
    echo "ยังไม่พบ WireGuard ในระบบ"
  fi

  if systemctl is-active --quiet wg-quick@wg0; then
    echo "บริการ WireGuard wg0 กำลังทำงาน"
  else
    echo "บริการ WireGuard wg0 ยังไม่ทำงาน หรือยังไม่ได้ตั้งค่า"
  fi

  if command -v openvpn >/dev/null 2>&1; then
    echo "ติดตั้งคำสั่ง OpenVPN แล้ว"
    openvpn --version | head -n 1
    if systemctl is-active --quiet openvpn-server@server; then
      echo "บริการ OpenVPN Server กำลังทำงาน"
    else
      echo "บริการ OpenVPN Server ยังไม่ทำงาน หรือยังไม่ได้ตั้งค่า"
    fi
  else
    echo "ยังไม่พบ OpenVPN ในระบบ"
  fi
}

while true; do
  แสดงเมนู
  read -r -p "กรุณาเลือกเมนู [1-7]: " ตัวเลือก

  case "$ตัวเลือก" in
    1)
      ติดตั้ง_wireguard
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    2)
      ติดตั้ง_openvpn
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    3)
      เพิ่มไคลเอนต์_openvpn
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    4)
      เพิกถอน_ไคลเอนต์_openvpn
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    5)
      แสดงไคลเอนต์ที่ออนไลน์
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    6)
      ตรวจสอบสถานะ
      read -r -p "กด Enter เพื่อกลับสู่เมนู..."
      ;;
    7)
      echo "ออกจากโปรแกรม"
      exit 0
      ;;
    *)
      echo "ตัวเลือกไม่ถูกต้อง กรุณาเลือก 1 ถึง 7"
      sleep 2
      ;;
  esac
done
