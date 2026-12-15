# 生成 install.sh：把 web/ 下的网页文件嵌入模板，输出 UTF-8(无BOM) + LF
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8 = New-Object System.Text.UTF8Encoding($false)
$map = [ordered]@{
	'gpsntp.uc'                 = '/usr/share/rpcd/ucode/gpsntp.uc'
	'luci-app-gpsntp.acl.json'  = '/usr/share/rpcd/acl.d/luci-app-gpsntp.json'
	'luci-app-gpsntp.menu.json' = '/usr/share/luci/menu.d/luci-app-gpsntp.json'
	'status.js'                 = '/www/luci-static/resources/view/gpsntp/status.js'
}
$sb = New-Object System.Text.StringBuilder
foreach ($k in $map.Keys) {
	$c = [IO.File]::ReadAllText("$root\web\$k", $utf8) -replace "`r`n", "`n"
	if (-not $c.EndsWith("`n")) { $c += "`n" }
	if ($c -match 'GPSNTP_EOF') { throw "$k contains delimiter" }
	[void]$sb.Append("cat > $($map[$k]) <<'GPSNTP_EOF'`n$c" + "GPSNTP_EOF`n")
}
$tpl = [IO.File]::ReadAllText("$root\src\install.tpl.sh", $utf8) -replace "`r`n", "`n"
$out = $tpl.Replace("@@WEBFILES@@`n", $sb.ToString())
[IO.File]::WriteAllText("$root\install.sh", $out, $utf8)
"install.sh written: $((Get-Item "$root\install.sh").Length) bytes"
