#!/usr/bin/env bash
set -e

# 颜色定义
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}  MeshCentral 自动化安装脚本 (支持 root 直接执行)   ${NC}"
echo -e "${GREEN}====================================================${NC}"

# 自动兼容 root 与普通 sudo 用户
if [ "$EUID" -eq 0 ]; then
  SUDO=""
else
  if ! command -v sudo >/dev/null 2>&1; then
    echo -e "${RED}当前非 root 用户且未安装 sudo，请切换到 root 用户后执行。${NC}"
    exit 1
  fi
  SUDO="sudo"
fi

# 1. 收集用户自定义配置信息
echo -e "\n${YELLOW}>>> 请输入基本配置信息：${NC}"
read -p "请输入你的公网域名 (例如 https://example.com): " dnsnames
read -p "请输入你的邮箱地址 (用于申请 Let's Encrypt 证书): " letsemail
read -p "请输入你的公司或组织名称 (用于客户端品牌显示): " coname
read -p "请输入要创建的管理员用户名: " meshuname

if [[ -z "$dnsnames" || -z "$letsemail" || -z "$coname" || -z "$meshuname" ]]; then
  echo -e "${RED}所有选项均不能为空，脚本退出。${NC}"
  exit 1
fi

# 自动生成随机强密码
meshpwd=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | fold -w 20 | head -n 1)
dbuser="meshuser_$(tr -dc 'a-z0-9' < /dev/urandom | fold -w 6 | head -n 1)"
dbpwd=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | fold -w 24 | head -n 1)

# 2. 更新系统并安装基础依赖
echo -e "\n${YELLOW}>>> 正在安装系统基础依赖 (curl, jq, gnupg, build-essential)...${NC}"
$SUDO apt-get update -y > /dev/null 2>&1
$SUDO apt-get install -y curl gnupg ca-certificates lsb-release jq gcc g++ make > /dev/null 2>&1

# 3. 安装 Node.js 22.x (LTS)
echo -e "${YELLOW}>>> 正在安装 Node.js 22.x LTS...${NC}"
curl -fsSL https://nodesource.com | $SUDO -E bash - > /dev/null 2>&1
$SUDO apt-get install -y nodejs > /dev/null 2>&1
$SUDO setcap 'cap_net_bind_service=+ep' "$(which node)"

# 4. 安装并配置 MongoDB 8.0 (带密码认证)
echo -e "${YELLOW}>>> 正在安装 MongoDB 8.0...${NC}"
DISTRO_ID=$(lsb_release -si | tr '[:upper:]' '[:lower:]')
DISTRO_CODENAME=$(lsb_release -cs)

curl -fsSL https://mongodb.org | $SUDO gpg --dearmor --yes -o /usr/share/keyrings/mongodb-server-8.0.gpg

if [ "$DISTRO_ID" = "ubuntu" ]; then
  echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] https://mongodb.org ${DISTRO_CODENAME}/mongodb-org/8.0 multiverse" | $SUDO tee /etc/apt/sources.list.d/mongodb-org-8.0.list > /dev/null
elif [ "$DISTRO_ID" = "debian" ]; then
  echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] http://mongodb.org ${DISTRO_CODENAME}/mongodb-org/8.0 main" | $SUDO tee /etc/apt/sources.list.d/mongodb-org-8.0.list > /dev/null
else
  echo -e "${RED}不支持的系统发行版: $DISTRO_ID${NC}"
  exit 1
fi

$SUDO apt-get update -y > /dev/null 2>&1
$SUDO apt-get install -y mongodb-org > /dev/null 2>&1
$SUDO systemctl enable mongod > /dev/null 2>&1
$SUDO systemctl start mongod

echo -e "${YELLOW}>>> 正在初始化 MongoDB 数据库与独立认证账号...${NC}"
sleep 3
mongosh --quiet --eval "
  use meshcentral;
  db.createUser({
    user: '${dbuser}',
    pwd: '${dbpwd}',
    roles: [{ role: 'readWrite', db: 'meshcentral' }]
  });
" > /dev/null

# 开启 MongoDB 强制认证
if ! grep -q "authorization: enabled" /etc/mongod.conf; then
  echo -e "\nsecurity:\n  authorization: enabled" | $SUDO tee -a /etc/mongod.conf > /dev/null
  $SUDO systemctl restart mongod
  sleep 3
fi

# 5. 创建专用低权限运行账户并安装 MeshCentral
echo -e "${YELLOW}>>> 正在创建专用系统运行用户并安装最新版 MeshCentral...${NC}"
if ! id -u meshcentral >/dev/null 2>&1; then
  $SUDO useradd -r -m -d /opt/meshcentral -s /usr/sbin/nologin meshcentral
fi

$SUDO mkdir -p /opt/meshcentral/meshcentral-data /opt/meshcentral/meshcentral-files
$SUDO chown -R meshcentral:meshcentral /opt/meshcentral

cd /opt/meshcentral
$SUDO -u meshcentral npm install meshcentral --no-fund --no-audit > /dev/null 2>&1

# 6. 使用 jq 生成干净的 config.json (包含 Hybrid + WebRTC + MongoDB 认证)
echo -e "${YELLOW}>>> 正在生成 Hybrid 混合模式与 WebRTC 配置文件...${NC}"
MONGO_URI="mongodb://${dbuser}:${dbpwd}@127.0.0.1:27017/meshcentral?authSource=meshcentral"

$SUDO -u meshcentral jq -n \
  --arg cert "$dnsnames" \
  --arg mongo "$MONGO_URI" \
  --arg email "$letsemail" \
  --arg coname "$coname" \
  '{
    "$schema": "https://githubusercontent.com",
    "settings": {
      "cert": $cert,
      "WANonly": false,
      "LANonly": false,
      "webrtc": true,
      "port": 443,
      "redirPort": 80,
      "MongoDb": $mongo,
      "MongoDbCol": "meshcentral",
      "plugins": {
        "enabled": true
      },
      "MaxInvalidLogin": {
        "time": 5,
        "count": 5,
        "coolofftime": 30
      }
    },
    "domains": {
      "": {
        "title": ($coname + " Support"),
        "newAccounts": false,
        "userNameIsEmail": false,
        "agentInviteCodes": true,
        "agentCustomization": {
          "displayName": ($coname + " Support"),
          "description": ($coname + " Remote Agent"),
          "companyName": $coname,
          "serviceName": ($coname + "Remote")
        }
      }
    },
    "letsencrypt": {
      "email": $email,
      "names": $cert,
      "production": true
    }
  }' > /opt/meshcentral/meshcentral-data/config.json

# 7. 配置 Systemd 后台服务
echo -e "${YELLOW}>>> 正在配置 Systemd 服务...${NC}"
$SUDO tee /etc/systemd/system/meshcentral.service > /dev/null <<EOF
[Unit]
Description=MeshCentral Server
After=network.target mongod.service
Requires=mongod.service

[Service]
Type=simple
LimitNOFILE=1000000
ExecStart=$(which node) /opt/meshcentral/node_modules/meshcentral
Environment=NODE_ENV=production
WorkingDirectory=/opt/meshcentral
User=meshcentral
Group=meshcentral
Restart=always
RestartSec=10s

[Install]
WantedBy=multi-user.target
EOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable meshcentral.service > /dev/null 2>&1

# 8. 创建管理员账号并首次启动申请 SSL 证书
echo -e "${YELLOW}>>> 正在创建管理员账号...${NC}"
$SUDO -u meshcentral node /opt/meshcentral/node_modules/meshcentral --createaccount "$meshuname" --pass "$meshpwd" --email "$letsemail" > /dev/null 2>&1
$SUDO -u meshcentral node /opt/meshcentral/node_modules/meshcentral --adminaccount "$meshuname" > /dev/null 2>&1

echo -e "${YELLOW}>>> 正在启动服务并自动申请 Let's Encrypt 证书 (约需 15 秒)...${NC}"
$SUDO systemctl start meshcentral.service
sleep 15

# 9. 初始化默认设备组 (无人值守/静默连接模式 consent=0)
echo -e "${YELLOW}>>> 正在初始化默认设备组...${NC}"
$SUDO -u meshcentral node /opt/meshcentral/node_modules/meshcentral/meshctrl.js --url "wss://${dnsnames}:443" --loginuser "$meshuname" --loginpass "$meshpwd" AddDeviceGroup --name "$coname" > /dev/null 2>&1 || true
$SUDO -u meshcentral node /opt/meshcentral/node_modules/meshcentral/meshctrl.js --url "wss://${dnsnames}:443" --loginuser "$meshuname" --loginpass "$meshpwd" EditDeviceGroup --group "$coname" --desc "${coname} Support Group" --consent 0 > /dev/null 2>&1 || true
$SUDO -u meshcentral node /opt/meshcentral/node_modules/meshcentral/meshctrl.js --url "wss://${dnsnames}:443" --loginuser "$meshuname" --loginpass "$meshpwd" EditUser --userid "$meshuname" --realname "${coname} Admin" > /dev/null 2>&1 || true

$SUDO systemctl restart meshcentral.service

echo -e "\n${GREEN}====================================================${NC}"
echo -e "${GREEN}  MeshCentral 安装完成！请妥善保存以下凭据信息：${NC}"
echo -e "${GREEN}====================================================${NC}"
echo -e "后台访问地址 : ${YELLOW}https://${dnsnames}${NC}"
echo -e "管理员用户名 : ${YELLOW}${meshuname}${NC}"
echo -e "管理员密码   : ${YELLOW}${meshpwd}${NC}"
echo -e "----------------------------------------------------"
echo -e "MongoDB 数据库 : ${YELLOW}meshcentral${NC}"
echo -e "MongoDB 用户名 : ${YELLOW}${dbuser}${NC}"
echo -e "MongoDB 密码   : ${YELLOW}${dbpwd}${NC}"
echo -e "服务运行用户   : ${YELLOW}meshcentral (独立受限系统账号)${NC}"
echo -e "${GREEN}====================================================${NC}"
