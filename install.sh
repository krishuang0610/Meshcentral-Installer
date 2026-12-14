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

show_login() {
  local url label username password
  {
    IFS= read -r url
    read -r label username password
  } <"$state/credentials.txt"
  [[ $label == MeshCentral && -n $password ]] || die '初始凭据文件格式异常。'
  printf '\n后台地址  %s\n管理员    %s\n' "$url" "$username"
  if [[ -t 1 ]]; then
    printf '初始密码  %s\n' "$password"
  else
    printf '非交互输出已隐藏密码。请在终端运行 sudo bash install.sh --credentials 查看。\n'
  fi
  printf '完整凭据  %s/credentials.txt（仅 root 可读）\n\n' "$state"
}
if [[ $# == 1 && $1 == --credentials ]]; then
  [[ $EUID == 0 ]] || die '请使用 sudo bash install.sh --credentials。'
  [[ -f $state/credentials.txt ]] || die '未找到此脚本保存的初始凭据。'
  show_login
  exit 0
fi

mode=install
channel=
for arg in "$@"; do
  case "$arg" in
    --check) mode=check ;;
    stable|latest) [[ -z $channel ]] || die '只可选择一个版本通道。'; channel=$arg ;;
    -h|--help) printf '用法 bash install.sh [--check] [stable|latest]\nsudo bash install.sh --credentials 显示已保存的初始登录信息\n仅检查不会更新已有服务。安装默认推荐 stable。\n'; exit 0 ;;
    *) die "未知参数 $arg" ;;
  esac
done

# 在空目录解析完整依赖，避免读取已有项目的配置或更改其锁文件。
resolve_plan() {
  stage=查询版本
  plan=$(mktemp -d)
  trap 'rm -rf -- "$plan"' EXIT
  pushd "$plan" >/dev/null
  export npm_config_registry=https://registry.npmjs.org/
  export npm_config_prefer_online=true
  printf '{"name":"meshcentral-server","private":true}\n' >package.json
  npm view meshcentral dist-tags --json >tags.json
  node -e '
    const t=require("./tags.json");
    for(const key of ["stable","latest"]) console.log(key, t[key] || "未发布");
    console.log("本机 Node.js", process.version);
  '
  if [[ -z $channel && $mode == install ]]; then
    read -r -p '选择版本 stable 或 latest（回车使用 stable）: ' channel
  fi
  channel=${channel:-stable}
  [[ $channel == stable || $channel == latest ]] || die '只支持 stable 或 latest。'
  selected=$(node -e '
    const version=require("./tags.json")[process.argv[1]];
    if(typeof version!=="string" || !/^\d+\.\d+\.\d+$/.test(version)){
      console.error("所选标签不存在或指向预发布版，已停止。");process.exit(1);
    }
    console.log(version);
  ' "$channel")
  printf '选择 MeshCentral %s (%s)\n' "$selected" "$channel"
  stage=核对上游依赖
  npm pack "meshcentral@$selected" --ignore-scripts --json >pack.json
  archive="meshcentral-$selected.tgz"
  tar -xOf "$archive" package/meshcentral.js >server.js
  tar -xOf "$archive" package/meshctrl.js >ctrl.js
  node <<'JS'
const fs = require("fs");
const server = fs.readFileSync("server.js","utf8");
const ctrl = fs.readFileSync("ctrl.js","utf8");
if(!server.includes("meshcentral_") || !server.includes("hashpass") || !ctrl.includes("MESHCTRL_LOGINPASS"))
  throw Error("此版本的管理员认证接口需重新核对");
const pkg = require("./package.json");
pkg.dependencies = {meshcentral:require("./pack.json")[0].version};
const specs = Array.from(server.matchAll(/modules\.push\(\s*["']([^"']+)["']\s*\)/g),m=>m[1]);
for(const name of ["mongodb","@mongodb-js/saslprep","acme-client","otplib"]){
  const versions = [...new Set(specs.filter(s=>s.startsWith(name+"@")).map(s=>s.slice(name.length+1)))];
  if(versions.length!==1 || !/^\d+\.\d+\.\d+$/.test(versions[0]))
    throw Error("无法确认上游要求的依赖版本 "+name);
  pkg.dependencies[name]=versions[0];
}
console.log(pkg.dependencies);
fs.writeFileSync("package.json",JSON.stringify(pkg,null,2)+"\n");
JS
  stage=检查Node兼容性
  npm install --package-lock-only --ignore-scripts --engine-strict --no-fund --no-audit --include=prod
  node <<'JS'
const pkgs=require("./package-lock.json").packages;
const mc=pkgs["node_modules/meshcentral"];
if(!mc || mc.deprecated || !mc.integrity || mc.integrity!==require("./pack.json")[0].integrity)
  throw Error("MeshCentral 已弃用或包完整性不一致");
console.log("MeshCentral 要求 Node.js",mc.engines?.node || "未声明");
for(const [path,pkg] of Object.entries(pkgs)){
  if(path.endsWith("/glob") || pkg.deprecated)
    console.log(path, pkg.version, pkg.deprecated ? "已弃用" : "");
}
JS
  stage=审计候选依赖
  local rc=0
  npm audit --omit=dev --audit-level=high --json >audit.json || rc=$?
  node <<'JS'
const a=require("./audit.json");
if(a.error || !a.metadata?.vulnerabilities || !a.vulnerabilities)
  throw Error(a.error?.summary || "无法取得有效的 npm 审计结果");
const counts=a.metadata.vulnerabilities;
console.log("候选依赖审计",counts);
for(const [name,v] of Object.entries(a.vulnerabilities)){
  console.log(v.severity,name,v.range);
}
JS
  if (( rc != 0 )); then
    if (( rc != 1 )) || ! node -e 'const v=require("./audit.json").metadata.vulnerabilities;process.exit(v.high+v.critical>0?0:1)'; then
      die 'npm audit 执行失败。'
    fi
    printf '发现高危或严重风险。审计结果不代表漏洞一定可触发。\n' >&2
    if [[ $mode == check ]]; then exit 2; fi
    read -r -p '默认停止。确认已评估以上依赖风险并继续安装，请输入 INSTALL: ' consent
    [[ $consent == INSTALL ]] || die '已停止，未创建数据库、应用或凭据。'
  fi
  popd >/dev/null
}
if [[ $mode == check ]]; then
  if ! command -v npm >/dev/null || ! command -v node >/dev/null; then
    python3 -c 'import json,urllib.request
t=json.load(urllib.request.urlopen("https://registry.npmjs.org/-/package/meshcentral/dist-tags",timeout=20))
print("stable",t.get("stable"),"latest",t.get("latest"))'
    die '当前缺少 node 或 npm，仅查询了标签，未完成兼容性检查及审计。'
  fi
  resolve_plan
  exit 0
fi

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
  /etc/apt/sources.list.d/mongodb* /etc/apt/sources.list.d/nodesource*; do
  [[ ! -e $path && ! -L $path ]] || die "发现已有文件 $path，停止以免覆盖。"
done
for svc in meshcentral mongod; do
  if systemctl cat "$svc.service" >/dev/null 2>&1; then die "已有 $svc 服务。"; fi
done
if id meshcentral &>/dev/null || getent group meshcentral >/dev/null; then die '已有 meshcentral 用户或组。'; fi
if command -v mongod >/dev/null; then die '发现已有 MongoDB，请使用干净主机。'; fi
repo=/etc/apt/sources.list.d/mesh-install.list
keydir=/etc/apt/keyrings/mesh-install
sources() {
  cat <<EOF
deb [arch=amd64 signed-by=$keydir-node.gpg] https://deb.nodesource.com/node_24.x nodistro main
deb [arch=amd64 signed-by=$keydir-mongo.gpg] https://repo.mongodb.org/apt/$ID $VERSION_CODENAME/mongodb-org/8.0 $component
EOF
}
if [[ -e $repo || -L $repo ]]; then
  if [[ ! -f $repo || -L $repo ]] || ! sources | cmp -s - "$repo"; then die '已有不同的软件源配置，拒绝覆盖。'; fi
elif command -v node >/dev/null || [[ -e $keydir-node.gpg || -e $keydir-mongo.gpg ]]; then
  die '已有 Node.js 或同名密钥，请使用干净主机。'
fi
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
if [[ ! -e $repo ]]; then
  install -d -m 755 /etc/apt/keyrings
  keys=$(mktemp -d)
  trap 'rm -rf -- "$keys"' EXIT
  curl -fsSL --retry 3 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o "$keys/node.gpg"
  curl -fsSL --retry 3 https://pgp.mongodb.com/server-8.0.asc | gpg --dearmor -o "$keys/mongo.gpg"
  install -m 644 "$keys/node.gpg" "$keydir-node.gpg"
  install -m 644 "$keys/mongo.gpg" "$keydir-mongo.gpg"
  sources >"$repo"
  rm -rf -- "$keys"
  trap - EXIT
fi
apt-get -o APT::Update::Error-Mode=any update
apt-get install -y --no-remove nodejs
[[ $(node -p 'process.versions.node') == 24.* ]] || die '未找到 Node.js 24 LTS。'
resolve_plan
stage=安装MongoDB
apt-get install -y --no-remove mongodb-org
install -d -m 700 "$state"
install -m 600 "$plan/audit.json" "$state/audit.json"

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
install -o meshcentral -g meshcentral -m 600 "$plan/package.json" "$plan/package-lock.json" "$base/"
as_mesh npm ci --engine-strict --no-fund --no-audit --omit=dev
as_mesh node -e 'if(require("meshcentral/package.json").version!==process.argv[1])process.exit(1)' "$selected"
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
printf '管理员已创建，服务和证书尚待验证。\n'
show_login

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
printf 'MeshCentral %s 安装完成，请及时更换管理员初始密码。\n' "$selected"
show_login

