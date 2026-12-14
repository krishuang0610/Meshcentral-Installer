#!/usr/bin/env bash
# 新机专用。请先设置公网 DNS 并放行 TCP 80/443。请勿在已有数据库上执行。
# 参考 https://github.com/techahold/Meshcentral-Installer
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C.UTF-8
umask 022
base=/opt/meshcentral
state=/root/meshcentral-install
unit=/etc/systemd/system/meshcentral.service
stage=预检
die() { printf '失败 [%s] %s\n' "$stage" "$*" >&2; exit 1; }
trap 'printf "失败 [%s] 第 %s 行，退出码 %s。请查看上方输出。\n" "$stage" "$LINENO" "$?" >&2' ERR

[[ $EUID == 0 ]] || die '请使用 sudo bash 运行。'
[[ -d /run/systemd/system ]] || die '需要运行 systemd 的服务器。'
# shellcheck disable=SC1091
source /etc/os-release
case "$ID/${VERSION_CODENAME:-}" in
  ubuntu/jammy|ubuntu/noble) component=multiverse ;;
  debian/bookworm) component=main ;;
  *) die '支持 Ubuntu 22.04、24.04 和 Debian 12。' ;;
esac
[[ $(dpkg --print-architecture) == amd64 ]] || die '此版本限 amd64。'
grep -qw avx /proc/cpuinfo || die 'MongoDB 8.0 需要 CPU 提供 AVX。'
exec 9>/run/meshcentral-install.lock
flock -n 9 || die '另一个安装进程正在运行。'
for path in "$base" "$state" "$unit" /etc/mongod.conf /var/lib/mongodb /var/lib/mongo \
  /etc/apt/sources.list.d/{mongodb*,nodesource*,mesh-install*} /etc/apt/keyrings/mesh-install*; do
  [[ ! -e $path && ! -L $path ]] || die "发现已有文件 $path，停止以免覆盖。"
done
for svc in meshcentral mongod; do
  if systemctl cat "$svc.service" >/dev/null 2>&1; then die "已有 $svc 服务。"; fi
done
if id meshcentral &>/dev/null || getent group meshcentral >/dev/null; then die '已有 meshcentral 用户或组。'; fi
if command -v mongod >/dev/null || command -v node >/dev/null; then die '发现已有 MongoDB 或 Node.js，请使用干净主机。'; fi
check_ports() {
  local used
  used=$(ss -H -ltn '( sport = :80 or sport = :443 or sport = :27017 )') || die '无法查询端口。'
  [[ -z $used ]] || die "端口已被占用 $used"
}
if command -v ss >/dev/null; then check_ports; fi
read -r -p '公网域名（不含协议、端口或路径）: ' host
read -r -p '证书和管理员邮箱: ' email
read -r -p '公司名称: ' company
read -r -p '管理员用户名（小写字母开头）: ' admin
host=${host,,}
domain_re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
[[ $host =~ $domain_re && ${#host} -le 253 ]] || die '域名格式不正确。'
[[ $email =~ ^[a-zA-Z0-9._%+-]+@[^@]+$ && ${email#*@} =~ $domain_re ]] || die '请输入有效邮箱，域名使用小写。'
[[ $admin =~ ^[a-z][a-z0-9_.-]{0,31}$ ]] || die '用户名限 1–32 位小写字母、数字、点、下划线和短横线。'
[[ $company =~ [^[:space:]] && ! $company =~ [[:cntrl:]] && ${#company} -le 40 ]] || die '公司名称需 1–40 个可打印字符。'
getent ahosts "$host" >/dev/null || die '域名在本机无法解析。'

stage=安装依赖
export DEBIAN_FRONTEND=noninteractive
apt-get -o APT::Update::Error-Mode=any update
apt-get install -y ca-certificates curl gnupg openssl iproute2 build-essential python3
check_ports
install -d -m 700 "$state"
install -d -m 755 /etc/apt/keyrings
keydir=/etc/apt/keyrings/mesh-install
curl -fsSL --retry 3 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o "$keydir-node.gpg"
curl -fsSL --retry 3 https://pgp.mongodb.com/server-8.0.asc | gpg --dearmor -o "$keydir-mongo.gpg"
chmod 644 "$keydir-node.gpg" "$keydir-mongo.gpg"
cat >/etc/apt/sources.list.d/mesh-install.list <<EOF
deb [arch=amd64 signed-by=$keydir-node.gpg] https://deb.nodesource.com/node_22.x nodistro main
deb [arch=amd64 signed-by=$keydir-mongo.gpg] https://repo.mongodb.org/apt/$ID $VERSION_CODENAME/mongodb-org/8.0 $component
EOF
apt-get -o APT::Update::Error-Mode=any update
apt-get install -y --no-remove nodejs mongodb-org
version=$(node -p 'process.versions.node')
if [[ $version != 22.* ]] || ! dpkg --compare-versions "$version" ge 22.21.1; then
  die "不兼容的 Node.js $version"
fi
npm --version

stage=保存初始凭据
umask 077
dbadminpw=$(openssl rand -hex 32)
dbpw=$(openssl rand -hex 32)
webpw=$(openssl rand -hex 20)
webpw="Mc9!$webpw"
printf 'https://%s/\nMeshCentral  %s  %s\nMongoDB admin  meshDbAdmin  %s\nMongoDB meshcentral  meshApp  %s\n' \
  "$host" "$admin" "$webpw" "$dbadminpw" "$dbpw" >"$state/credentials.txt"

stage=启用数据库认证
systemctl stop mongod
cp -p /etc/mongod.conf "$state/mongod.conf.orig"
if grep -Eq '^[[:space:]]*security[[:space:]]*:' /etc/mongod.conf; then die '已有安全配置，拒绝追加重复配置。'; fi
grep -Eq '^[[:space:]]+bindIp:[[:space:]]+127\.0\.0\.1[[:space:]]*$' /etc/mongod.conf || die '数据库未限定到本机。'
printf '\nsecurity:\n  authorization: enabled\n' >>/etc/mongod.conf
systemctl enable --now mongod
mongo() { timeout 40 mongosh --quiet --norc 'mongodb://127.0.0.1:27017/admin?directConnection=true&serverSelectionTimeoutMS=2000' --eval "$1"; }
wait_for() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    (( SECONDS < end )) || die '等待超时。请检查服务日志、DNS 和防火墙。'
    sleep 3
  done
}
ping_db() { mongo 'if (!db.runCommand({ping:1}).ok) quit(1)' >/dev/null 2>&1; }
wait_for 60 ping_db
stage=创建数据库账户
printf '%s\n%s' "$dbadminpw" "$dbpw" | mongo '
const [adminPw,appPw] = require("fs").readFileSync(0,"utf8").split("\n");
db.createUser({user:"meshDbAdmin",pwd:adminPw,roles:[{role:"userAdminAnyDatabase",db:"admin"}]});
db.auth("meshDbAdmin",adminPw);
db.getSiblingDB("meshcentral").createUser({user:"meshApp",pwd:appPw,roles:[{role:"readWrite",db:"meshcentral"}]});
'
unset dbadminpw

stage=安装MeshCentral
useradd --system --user-group --create-home --home-dir "$base" --shell /usr/sbin/nologin meshcentral
cd "$base"
as_mesh() { runuser -u meshcentral -- "$@"; }
as_mesh mkdir -m 700 meshcentral-data meshcentral-files
printf '{"name":"meshcentral-server","private":true}\n' | as_mesh tee package.json >/dev/null
as_mesh npm install --save-exact --no-fund meshcentral@1.3.2 mongodb@4.17.2 @mongodb-js/saslprep@1.3.1 acme-client@4.2.5 otplib@13.4.1
stage=写入配置
printf '%s' "$dbpw" | as_mesh node -e '
const fs = require("fs");
const [cert,email,company] = process.argv.slice(1);
const pw = fs.readFileSync(0,"utf8");
const config = {
  settings:{cert, WANonly:false, LANonly:false, webRTC:true, port:443, redirPort:80, exactPorts:true,
    mongoDb:"mongodb://meshApp:"+pw+"@127.0.0.1:27017/meshcentral?authSource=meshcentral",
    mongoDbName:"meshcentral", plugins:{enabled:false}, maxInvalidLogin:{time:5,count:5,coolofftime:30}},
  domains:{"":{title:company+" Support", newAccounts:false, userNameIsEmail:false, agentInviteCodes:true,
    agentCustomization:{displayName:company+" Support", description:company+" Remote Agent",
      companyName:company,serviceName:"MeshSupportAgent"},
    userConsentFlags:{desktopnotify:true,terminalnotify:true,filenotify:true,
      desktopprompt:true,terminalprompt:true,fileprompt:true,desktopprivacybar:true}}},
  letsencrypt:{email,names:cert,production:true}
};
fs.writeFileSync("meshcentral-data/config.json",JSON.stringify(config,null,2)+"\n",{mode:0o600,flag:"wx"});
' -- "$host" "$email" "$company"
unset dbpw

stage=创建管理员
mc=node_modules/meshcentral
hashed=$(printf '%s' "$webpw" | as_mesh node -e '
require("meshcentral/pass").hash(require("fs").readFileSync(0,"utf8"),(err,salt,hash)=>{
  if(err) throw err;
  process.stdout.write(salt+","+hash);
},0);')
[[ $hashed == *,* ]] || die '密码散列生成失败。'
MESHCENTRAL_HASHPASS="$hashed" as_mesh timeout 300 node "$mc" --createaccount "$admin" --email "$email"
unset hashed
as_mesh timeout 120 node "$mc" --adminaccount "$admin"
check_db() {
  as_mesh node -e '
const {MongoClient}=require("mongodb");
const [user,org,phase,groupName]=process.argv.slice(1);
const client=new MongoClient(require("./meshcentral-data/config.json").settings.mongoDb,{serverSelectionTimeoutMS:5000});
(async()=>{
  await client.connect();
  const col=client.db("meshcentral").collection("meshcentral");
  const u=await col.findOne({_id:"user//"+user});
  if(!u || u.siteadmin!==4294967295 || !u.hash) throw Error("管理员验证失败");
  if(phase==="final"){
    if(u.realname!==org+" Admin") throw Error("管理员显示名称未生效");
    const group=await col.findOne({type:"mesh",name:groupName,desc:org+" Support Group"});
    if(!group) throw Error("设备组未生效");
  }
})().finally(()=>client.close()).catch(e=>{console.error(e.message);process.exitCode=1});
' -- "$admin" "$company" "$1" "${group:-$company}"
}
check_db admin

stage=配置服务
cat >"$unit" <<'UNIT'
[Unit]
Description=MeshCentral Server
After=network-online.target mongod.service
Wants=network-online.target
Requires=mongod.service

[Service]
Type=simple
User=meshcentral
Group=meshcentral
WorkingDirectory=/opt/meshcentral
ExecStart=/usr/bin/node /opt/meshcentral/node_modules/meshcentral
Environment=NODE_ENV=production
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
UMask=0077
LimitNOFILE=1000000
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 "$unit"
systemd-analyze verify "$unit"
systemctl daemon-reload
systemctl enable --now meshcentral
stage=等待受信任的HTTPS证书
https_ready() {
  systemctl is-active --quiet meshcentral &&
    curl --noproxy '*' --resolve "$host:443:127.0.0.1" --max-time 8 -fs "https://$host/" -o /dev/null
}
printf '等待证书，最多约 5 分钟。日志可用 journalctl -u meshcentral -f 查看。\n'
wait_for 300 https_ready
stage=初始化设备组
ctrl() {
  MESHCTRL_LOGINPASS="$webpw" as_mesh timeout 45 node "$mc/meshctrl.js" \
    "$@" --url wss://127.0.0.1:443 --loginuser "$admin"
}
group="$company"
if [[ $group =~ ^[0-9]+$ ]]; then group="$company Support"; fi
ctrl AddDeviceGroup "--name=$group" "--desc=$company Support Group"
ctrl EditUser --userid "user//$admin" "--realname=$company Admin"
unset webpw
wait_for 15 check_db final
https_ready || die '最终 HTTPS 检查失败。'
printf '安装完成 https://%s/\n初始凭据保存在 %s/credentials.txt，限 root 读取。请安全保存并及时更换初始密码。\n' "$host" "$state"
