# Builds the package and runs its tests in Docker: no Swift on Windows is needed.
# -Server also runs the check against the real server of this computer (it must be up with DEV_MODE=1).
param([switch]$Server)
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$extra = @()
if ($Server) {
    $id = docker compose -f "$root\server\compose.yaml" ps -q server
    if (-not $id) { Write-Error "The server is not running"; exit 1 }
    $extra = @("--network", "container:$id", "-e", "SERVER_URL=http://127.0.0.1:8080")
}
docker run --rm @extra -v "${root}:/repo:ro" -v ryadom-swift-build:/build -w /repo/app/Core swift:6.4.4-bookworm swift test --scratch-path /build
exit $LASTEXITCODE
