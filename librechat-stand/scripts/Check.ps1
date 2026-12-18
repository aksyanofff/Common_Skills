param([string]$Stand="$HOME/Documents/Репозитории/Projects-Agents/LibreChat-stand")
Push-Location -LiteralPath $Stand -ErrorAction Stop
try {
    Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'
    $d = @('--context','desktop-linux','compose','--profile','internet')
    docker @d ps -a
    if ($LASTEXITCODE -eq 0) {
        $id = docker @d ps -q api
        if ($id) {
            $since = docker --context desktop-linux inspect --format '{{.State.StartedAt}}' $id
            if ($since) {
                $logs = docker @d logs --no-color --since $since api 2>$null
                $loaded = [regex]::Matches(($logs -join "\n"),'deploymentSkills.*?Loaded (\d+) deployment skill')
                $count = if ($loaded.Count) {$loaded[-1].Groups[1].Value} else {'unknown'}
                $packages = @(Get-ChildItem runtime-skills -Directory | Where-Object {Test-Path (Join-Path $_.FullName SKILL.md)}).Count
                "Skills loaded=$count packages=$packages"
                "API error lines since start=$(@($logs | Select-String 'error:').Count)"
            }
            $probe = @"
const fs=require('fs');
for(const f of ['summary-renderer/server.cjs','committee-renderer/server.cjs','committee-renderer/rx-bridge.cjs','skill/program-committee/scripts/server.cjs','skill/program-committee/scripts/collect.cjs']){
  const path='/app/'+f;
  if(!fs.existsSync(path)){console.log('missing',f);continue}
  try{new (require('vm').Script)(fs.readFileSync(path,'utf8'));console.log('syntax OK',f)}catch{console.log('syntax check failed',f)}
}
const file='/app/committee-renderer/rx-bridge.cjs';
const url=fs.existsSync(file)&&fs.readFileSync(file,'utf8').match(/new URL\(['"](https:\/\/[\w.-]+\.directum360\.ru\/[\w./-]+)['"]/i);
if(url)fetch(url[1],{method:'HEAD',redirect:'manual',signal:AbortSignal.timeout(8000)}).then(r=>console.log('RX HEAD',r.status)).catch(e=>console.log('RX',e.cause?.code||e.name));
else console.log('RX endpoint unknown');
"@
            $probe | docker @d exec -T api node
        }
    }
    $local='http://127.0.0.1:3080'
    $remote=[regex]::Match((Get-Content README.md -Raw),'https://[a-zA-Z0-9.-]+\.ngrok-free\.dev/api/config').Value
    foreach($url in "$local/health","$local/api/config",$remote){
        if(!$url){'Tunnel URL unknown';continue}
        try{
            $r=Invoke-WebRequest $url -Headers @{'ngrok-skip-browser-warning'='true'} -TimeoutSec 10 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
            "$url HTTP $($r.StatusCode)"
            if($r.StatusCode -ne 200){continue}
            if($url.EndsWith('/health')){"OK=$($r.Content.Trim() -eq 'OK')";continue}
            $cfg=$r.Content | ConvertFrom-Json -ErrorAction Stop
            "registrationEnabled=$($cfg.registrationEnabled) emailLoginEnabled=$($cfg.emailLoginEnabled)"
        }catch{"$url failed $($_.Exception.GetType().Name)"}
    }
} finally {Pop-Location}
