# Runs all server tests against the PostgreSQL container, in a temporary database.
Set-Location $PSScriptRoot
docker compose up -d --wait db
$pw = (Get-Content .env | Where-Object { $_ -like 'DB_PASSWORD=*' }).Substring(12)
$env:TEST_DATABASE_URL = "postgres://ryadom:$pw@127.0.0.1:55432/ryadom"
go test -count=1 @args ./...
