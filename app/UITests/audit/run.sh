#!/bin/bash
# Audit only. $1 = part
set -uo pipefail
part=$1; cd "$GITHUB_WORKSPACE/app"
export TEST_RUNNER_REPO="$GITHUB_WORKSPACE" TEST_RUNNER_SERVER_LOG="$GITHUB_WORKSPACE/app/server.log" TEST_RUNNER_ADMIN="$(openssl rand -hex 16)"
dev="iPhone 17"; conf=Debug
case $part in
 small) dev="Audit small"; xcrun simctl create "$dev" "iPhone SE (3rd generation)";;
 large) dev="Audit large"; xcrun simctl create "$dev" "iPhone 17 Pro Max";;
 release) conf=Release;;
esac
xcrun simctl list devices available | grep -q "$dev (" || xcrun simctl create "$dev" "$dev"
dest="platform=iOS Simulator,name=$dev"
xcrun simctl boot "$dev" & 
brew install --quiet postgresql@17 & 
xcodebuild build-for-testing -project Ryadom.xcodeproj -scheme Ryadom -configuration $conf -destination "$dest" -derivedDataPath build CODE_SIGN_IDENTITY=- > build.log 2>&1 || { grep -E "error:" build.log; exit 1; }
wait
grep -E "warning:|BUILD" build.log | sort -u | head -30; xcodebuild -version; sw_vers
for i in 1 2 3; do [ -x "$(brew --prefix)/opt/postgresql@17/bin/initdb" ] && break; echo "postgres again"; sleep 5; brew install --quiet postgresql@17; done
export PATH="$(brew --prefix postgresql@17)/bin:$PATH" LC_ALL=C
initdb -D /tmp/pg -U ryadom >/dev/null && pg_ctl -D /tmp/pg -o "-p 55432" -l /tmp/pg.log -w start >/dev/null && createdb -h 127.0.0.1 -p 55432 -U ryadom ryadom
(cd ../server && go build -o /tmp/server .)
up() { (cd ../server && DATABASE_URL="postgres://ryadom@127.0.0.1:55432/ryadom?sslmode=disable" CODE_SECRET="$(openssl rand -hex 32)" ADMIN_PASSWORD="$TEST_RUNNER_ADMIN" DEV_MODE=1 nohup /tmp/server >> "$GITHUB_WORKSPACE/app/server.log" 2>&1 &); for i in $(seq 60); do curl -sf http://127.0.0.1:8080/healthz && break; sleep 1; done; }
up
xcrun simctl bootstatus "$dev" -b >/dev/null
xcrun simctl status_bar "$dev" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
xcrun simctl location "$dev" set 43.238,76.889
fresh() { xcrun simctl terminate "$dev" app.ryadom.ios 2>/dev/null; xcrun simctl uninstall "$dev" app.ryadom.ios 2>/dev/null; xcrun simctl keychain "$dev" reset; xcrun simctl privacy "$dev" reset all 2>/dev/null; }
bad=0
t() { xcodebuild test-without-building -project Ryadom.xcodeproj -scheme Ryadom -configuration $conf -destination "$dest" -derivedDataPath build -only-testing:RyadomUITests/AuditTests/$1 -resultBundlePath $1.xcresult > $1.log 2>&1 || bad=1
      grep -E "error:|Test Case|SHOT|AUTO|Executed" $1.log | sort -u; xcrun xcresulttool export attachments --path $1.xcresult --output-path pictures/$1 >/dev/null 2>&1; }
case $part in
 errors) fresh; t testErr1SignIn; pkill -f /tmp/server; sleep 1; t testErr2ServerDown; fresh; t testErr3SignInDown; up; fresh; t testErr4Denied;;
 splash) fresh; t testErr1SignIn; app=$(find build/Build/Products -name Ryadom.app -maxdepth 2 | head -1)
   mkdir -p pictures/splash
   for run in signed-in first; do
     [ $run = first ] && { fresh; xcrun simctl install "$dev" "$app"; }
     xcrun simctl terminate "$dev" app.ryadom.ios 2>/dev/null; sleep 2
     xcrun simctl launch "$dev" app.ryadom.ios -AppleLanguages "(ru)" -AppleLocale ru_KZ -noOffers >/dev/null &
     for i in $(seq -w 1 14); do xcrun simctl io "$dev" screenshot "pictures/splash/$run-$i.png" >/dev/null 2>&1; done; wait
   done; xcrun simctl io "$dev" screenshot pictures/splash/end.png; t testOffers;;
 launch) fresh; app=$(find build/Build/Products -name Ryadom.app -maxdepth 2 | head -1); xcrun simctl install "$dev" "$app"; mkdir -p pictures/launch
   xcrun simctl io "$dev" screenshot pictures/launch/home-icon.png
   for look in light dark; do xcrun simctl ui "$dev" appearance $look; xcrun simctl terminate "$dev" app.ryadom.ios; sleep 2
     # iOS keeps its launch screen while the app waits for a debugger
     xcrun simctl launch --wait-for-debugger "$dev" app.ryadom.ios; sleep 3; xcrun simctl io "$dev" screenshot pictures/launch/launch-$look.png; done;;
 small) fresh; t testSizeSmall;; large) fresh; t testSizeLarge;; release) fresh; t testRelease;;
 *) for x in $(tr , ' ' <<<"$part"); do fresh; t test$x; done;;
esac
sed -i '' -E 's/code [0-9]{6}/code ******/' server.log
exit $bad
