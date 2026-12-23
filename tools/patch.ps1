param(
    [ValidateSet('Install','Restore','Check')][string]$Mode = 'Install',
    [string]$GameDir = ''
)
# 한글패치 설치기 (게임 데이터 미포함 차분 패치)
# data.zip 안의 manifest.json과 차분(B4K1)으로 내 PC의 원본 파일에서 한글 파일을 만든다.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -TypeDefinition @'
using System;
using System.IO;
public static class KoDelta {
    static void ReadFull(Stream s, byte[] b, int n) {
        int o = 0; while (o < n) { int r = s.Read(b, o, n - o); if (r <= 0) throw new IOException("delta truncated"); o += r; }
    }
    public static void Apply(string basePath, Stream d, string outPath) {
        byte[] h = new byte[8]; ReadFull(d, h, 8);
        if (h[0] != 'B' || h[1] != '4' || h[2] != 'K' || h[3] != '1') throw new IOException("bad delta header");
        long expected = BitConverter.ToUInt32(h, 4);
        FileStream src = string.IsNullOrEmpty(basePath) ? null : new FileStream(basePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20);
        try {
            using (FileStream o = new FileStream(outPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
                byte[] buf = new byte[1 << 20]; byte[] op = new byte[1]; byte[] num = new byte[8];
                while (true) {
                    int r = d.Read(op, 0, 1);
                    if (r <= 0) break;
                    long len;
                    if (op[0] == 'C') {
                        ReadFull(d, num, 8);
                        long off = BitConverter.ToUInt32(num, 0); len = BitConverter.ToUInt32(num, 4);
                        if (src == null || off + len > src.Length) throw new IOException("copy outside base");
                        src.Position = off;
                        while (len > 0) { int n = (int)Math.Min(buf.Length, len); ReadFull(src, buf, n); o.Write(buf, 0, n); len -= n; }
                    } else if (op[0] == 'L') {
                        ReadFull(d, num, 4); len = BitConverter.ToUInt32(num, 0);
                        while (len > 0) { int n = (int)Math.Min(buf.Length, len); ReadFull(d, buf, n); o.Write(buf, 0, n); len -= n; }
                    } else throw new IOException("bad delta op");
                }
                if (o.Length != expected) throw new IOException("size mismatch");
            }
        } finally { if (src != null) src.Dispose(); }
    }
}
public static class KoUnity {
    static uint BE32(byte[] b, int o) { return (uint)(b[o] << 24 | b[o+1] << 16 | b[o+2] << 8 | b[o+3]); }
    static void ReadFull(Stream s, byte[] b, int n) {
        int o = 0; while (o < n) { int r = s.Read(b, o, n - o); if (r <= 0) throw new IOException("bundle truncated"); o += r; }
    }
    static byte[] Lz4(byte[] src, int size) {
        byte[] dst = new byte[size]; int s = 0, d = 0;
        while (s < src.Length) {
            int tok = src[s++]; int l = tok >> 4;
            if (l == 15) { int b; do { b = src[s++]; l += b; } while (b == 255); }
            Buffer.BlockCopy(src, s, dst, d, l); s += l; d += l;
            if (s >= src.Length) break;
            int dist = src[s] | (src[s+1] << 8); s += 2;
            int m = tok & 15;
            if (m == 15) { int b; do { b = src[s++]; m += b; } while (b == 255); }
            m += 4;
            int from = d - dist; if (dist <= 0 || from < 0) throw new IOException("bad lz4");
            for (int k = 0; k < m; k++) dst[d++] = dst[from + k];
        }
        if (d != size) throw new IOException("lz4 size mismatch");
        return dst;
    }
    static byte[] Unpack(byte[] data, int size, int codec) {
        if (codec == 0) return data;
        if (codec == 2 || codec == 3) return Lz4(data, size);
        throw new IOException("unsupported bundle compression " + codec);
    }
    // 원본 뒤에 압축을 푼 블록을 이어 붙인 임시 기준 파일을 만든다. 표는 (위치, 압축 크기, 원래 크기, 방식) uint32 네 개씩.
    public static void AppendBlocks(string path, Stream table, string outPath) {
        File.Copy(path, outPath, false); File.SetAttributes(outPath, FileAttributes.Normal);
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (FileStream o = new FileStream(outPath, FileMode.Append, FileAccess.Write, FileShare.None, 1 << 20))
        using (BinaryReader t = new BinaryReader(table)) {
            int n = (int)t.ReadUInt32();
            for (int i = 0; i < n; i++) {
                long off = t.ReadUInt32(); int c = (int)t.ReadUInt32(); int u = (int)t.ReadUInt32(); int codec = (int)t.ReadUInt32();
                byte[] blk = new byte[c]; f.Position = off; ReadFull(f, blk, c);
                o.Write(Unpack(blk, u, codec), 0, u);
            }
        }
    }
    public static void ToRaw(string path, string outPath) {
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (FileStream o = new FileStream(outPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
            byte[] head = new byte[512]; ReadFull(f, head, (int)Math.Min(512, f.Length));
            int p = 8; uint ver = BE32(head, p); p += 4;
            while (head[p] != 0) p++; p++; while (head[p] != 0) p++; p++;
            p += 8; int csz = (int)BE32(head, p); int usz = (int)BE32(head, p + 4); uint flags = BE32(head, p + 8); p += 12;
            if (ver >= 7) p += (16 - p % 16) % 16;
            byte[] info = new byte[csz];
            if ((flags & 0x80) != 0) { f.Position = f.Length - csz; ReadFull(f, info, csz); }
            else { f.Position = p; ReadFull(f, info, csz); p += csz; }
            if ((flags & 0x200) != 0) p += (16 - p % 16) % 16;
            byte[] table = Unpack(info, usz, (int)(flags & 63));
            int count = (int)BE32(table, 16); int t = 20;
            f.Position = p;
            for (int i = 0; i < count; i++, t += 10) {
                int u = (int)BE32(table, t); int c = (int)BE32(table, t + 4); int bf = table[t + 8] << 8 | table[t + 9];
                byte[] blk = new byte[c]; ReadFull(f, blk, c);
                byte[] raw = Unpack(blk, u, bf & 63);
                o.Write(raw, 0, u);
            }
        }
    }
}
'@

function Get-Sha([string]$p) { (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }

function Get-SteamLibraries {
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $v = Get-ItemProperty -Path $key -ErrorAction Stop
            foreach ($n in 'SteamPath', 'InstallPath') { if ($v.PSObject.Properties[$n]) { $roots.Add(($v.$n -replace '/', '\')) } }
        } catch {}
    }
    $libs = New-Object System.Collections.Generic.List[string]
    foreach ($r in $roots) {
        if (-not $libs.Contains($r)) { $libs.Add($r) }
        $vdf = Join-Path $r 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
                $p = $m.Groups[1].Value -replace '\\\\', '\'
                if (-not $libs.Contains($p)) { $libs.Add($p) }
            }
        }
    }
    $libs
}

function Find-Game($manifest, [string]$given) {
    $detect = $manifest.detect -replace '/', '\'
    if ($given) {
        $g = $given.Trim('"')
        if (Test-Path -LiteralPath (Join-Path $g $detect)) { return (Get-Item -LiteralPath $g).FullName }
        throw "지정한 폴더에서 $detect 을(를) 찾지 못했습니다: $g"
    }
    if ($manifest.steam_dir) {
        foreach ($lib in Get-SteamLibraries) {
            $cand = Join-Path $lib ('steamapps\common\' + $manifest.steam_dir)
            try { if (Test-Path -LiteralPath (Join-Path $cand $detect)) { return (Get-Item -LiteralPath $cand).FullName } } catch {}
        }
    }
    Write-Host "게임 폴더를 자동으로 찾지 못했습니다."
    Write-Host "Steam 라이브러리에서 게임 우클릭 > 관리 > 로컬 파일 보기로 열리는 폴더의 경로를 붙여 넣으세요."
    $g = (Read-Host '게임 폴더 경로').Trim().Trim('"')
    if ($g -and (Test-Path -LiteralPath (Join-Path $g $detect))) { return (Get-Item -LiteralPath $g).FullName }
    throw "게임 폴더가 아닙니다. $detect 이(가) 있는 폴더를 지정하세요."
}

$zipPath = Join-Path $PSScriptRoot 'data.zip'
if (-not (Test-Path -LiteralPath $zipPath)) { throw "data.zip이 없습니다. ZIP 압축을 전부 푼 뒤 다시 실행하세요." }
$zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $reader = New-Object IO.StreamReader($zip.GetEntry('manifest.json').Open(), [Text.Encoding]::UTF8)
    $manifest = $reader.ReadToEnd() | ConvertFrom-Json
    $reader.Dispose()
    Write-Host "== $($manifest.title) =="
    if ($manifest.process -and (Get-Process -Name $manifest.process -ErrorAction SilentlyContinue)) { throw "게임이 실행 중입니다. 게임을 종료한 뒤 다시 실행하세요." }
    $root = Find-Game $manifest $GameDir
    $backup = Join-Path $root '_ko_patch_backup'
    Write-Host "게임 폴더: $root"

    # 상태 조사
    $plan = @()
    foreach ($f in $manifest.files) {
        $rel = $f.file -replace '/', '\'
        $target = Join-Path $root $rel
        $bak = Join-Path $backup $rel
        $cur = $null
        if (Test-Path -LiteralPath $target -PathType Leaf) { $cur = Get-Sha $target }
        $state = 'other'
        if ($cur -eq $f.patched_sha256) { $state = 'patched' }
        elseif ($f.kind -eq 'replace' -and $cur -eq $f.base_sha256) { $state = 'original' }
        elseif ($f.kind -eq 'add' -and $cur -eq $null) { $state = 'original' }
        $plan += [pscustomobject]@{ f = $f; rel = $rel; target = $target; bak = $bak; cur = $cur; state = $state }
    }
    $nOrig = @($plan | Where-Object state -eq 'original').Count
    $nPat = @($plan | Where-Object state -eq 'patched').Count
    $other = @($plan | Where-Object state -eq 'other')

    if ($Mode -eq 'Check') {
        Write-Host "파일 $($plan.Count)개: 원본 $nOrig, 한글패치 적용 $nPat, 알 수 없음 $($other.Count)"
        foreach ($p in $other) { Write-Host "  알 수 없는 파일: $($p.rel)" }
        if (Test-Path -LiteralPath $backup) { Write-Host "원본 백업 폴더: $backup" } else { Write-Host "원본 백업 폴더 없음" }
        return
    }

    if ($Mode -eq 'Restore') {
        $bad = @()
        foreach ($p in $plan) {
            if ($p.f.kind -eq 'replace' -and $p.state -ne 'original') {
                if (-not (Test-Path -LiteralPath $p.bak) -or (Get-Sha $p.bak) -ne $p.f.base_sha256) { $bad += $p.rel }
            }
        }
        if ($bad.Count) {
            foreach ($b in $bad) { Write-Host "  원본 백업이 없거나 다릅니다: $b" }
            throw "원본으로 되돌릴 수 없는 파일이 있습니다. Steam에서 '게임 파일 무결성 검사'를 실행하세요."
        }
        $n = 0
        foreach ($p in $plan) {
            if ($p.f.kind -eq 'replace') {
                if ($p.state -ne 'original') { Copy-Item -LiteralPath $p.bak -Destination $p.target -Force; $n++ }
            } elseif ($p.cur -ne $null) {
                if ($p.state -eq 'patched') { Remove-Item -LiteralPath $p.target -Force; $n++ }
                else { Write-Host "  패치가 만든 파일이 아니어서 남겨 둡니다: $($p.rel)" }
            }
        }
        if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force }
        # 패치가 만든 빈 폴더 정리
        foreach ($p in ($plan | Where-Object { $_.f.kind -eq 'add' })) {
            $d = Split-Path -Parent $p.target
            while ($d -and $d.Length -gt $root.Length -and (Test-Path -LiteralPath $d) -and -not (Get-ChildItem -LiteralPath $d -Force | Select-Object -First 1)) {
                Remove-Item -LiteralPath $d -Force; $d = Split-Path -Parent $d
            }
        }
        Write-Host "원상복구 완료 ($($n)개 파일)."
        return
    }

    # Install
    if ($other.Count) {
        foreach ($p in $other) { Write-Host "  이 패치가 모르는 파일: $($p.rel)" }
        throw "게임 버전이 다르거나 다른 모드가 적용된 파일이 있습니다. 아무것도 바꾸지 않았습니다. (게임 업데이트 뒤라면 패치도 새로 만들어야 합니다)"
    }
    $todo = @($plan | Where-Object state -eq 'original')
    if (-not $todo.Count) { Write-Host "이미 설치되어 있습니다."; return }
    foreach ($p in $todo) {
        if ($p.f.kind -eq 'add' -and $p.f.base) {
            $b = Join-Path $root ($p.f.base -replace '/', '\')
            if (-not (Test-Path -LiteralPath $b) -or (Get-Sha $b) -ne $p.f.base_sha256) { throw "원본 파일이 다릅니다: $($p.f.base). 아무것도 바꾸지 않았습니다." }
        }
    }
    # 1) 임시 파일 생성과 검증
    $made = @()
    try {
        $i = 0
        foreach ($p in $todo) {
            $i++
            Write-Progress -Activity '한글 파일 만드는 중' -Status $p.rel -PercentComplete ([int](100 * $i / $todo.Count))
            $tmp = $p.target + '.kotmp'
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            $dir = Split-Path -Parent $tmp
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $base = $null
            if ($p.f.kind -eq 'replace') { $base = $p.target }
            elseif ($p.f.base) { $base = Join-Path $root ($p.f.base -replace '/', '\') }
            $rawTmp = $null
            if ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'unityfs_raw') {
                $rawTmp = $p.target + '.koraw'
                if (Test-Path -LiteralPath $rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
                [KoUnity]::ToRaw($base, $rawTmp)
                $made += $rawTmp
                if ((Get-Sha $rawTmp) -ne $p.f.base_raw_sha256) { throw "원본 번들의 압축을 푼 결과가 다릅니다: $($p.rel)" }
                $base = $rawTmp
            } elseif ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'append_blocks') {
                $rawTmp = $p.target + '.koraw'
                if (Test-Path -LiteralPath $rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
                $made += $rawTmp
                $t = $zip.GetEntry($p.f.blocks).Open()
                try { [KoUnity]::AppendBlocks($base, $t, $rawTmp) } finally { $t.Dispose() }
                $base = $rawTmp
            }
            $s = $zip.GetEntry($p.f.delta).Open()
            try { [KoDelta]::Apply($base, $s, $tmp) } finally { $s.Dispose() }
            if ($rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
            $made += $tmp
            if ((Get-Sha $tmp) -ne $p.f.patched_sha256) { throw "만든 파일이 예상과 다릅니다: $($p.rel)" }
        }
        Write-Progress -Activity '한글 파일 만드는 중' -Completed
    } catch {
        foreach ($t in $made) { if (Test-Path -LiteralPath $t) { Remove-Item -LiteralPath $t -Force } }
        throw
    }
    # 2) 원본 백업 후 교체
    $done = @()
    try {
        foreach ($p in $todo) {
            if ($p.f.kind -eq 'replace') {
                $bdir = Split-Path -Parent $p.bak
                if (-not (Test-Path -LiteralPath $bdir)) { New-Item -ItemType Directory -Force -Path $bdir | Out-Null }
                if (-not (Test-Path -LiteralPath $p.bak) -or (Get-Sha $p.bak) -ne $p.f.base_sha256) { Copy-Item -LiteralPath $p.target -Destination $p.bak -Force }
                Remove-Item -LiteralPath $p.target -Force
            }
            Move-Item -LiteralPath ($p.target + '.kotmp') -Destination $p.target
            $done += $p
        }
    } catch {
        Write-Host "교체 중 오류가 나서 되돌립니다."
        foreach ($p in $done) {
            if ($p.f.kind -eq 'replace') { Copy-Item -LiteralPath $p.bak -Destination $p.target -Force }
            else { Remove-Item -LiteralPath $p.target -Force -ErrorAction SilentlyContinue }
        }
        foreach ($p in $todo) {
            $t = $p.target + '.kotmp'; if (Test-Path -LiteralPath $t) { Remove-Item -LiteralPath $t -Force }
            if ($p.f.kind -eq 'replace' -and -not (Test-Path -LiteralPath $p.target) -and (Test-Path -LiteralPath $p.bak)) { Copy-Item -LiteralPath $p.bak -Destination $p.target }
        }
        throw
    }
    Write-Host "설치 완료 ($($todo.Count)개 파일). 원본은 $backup 에 보관했습니다."
} catch {
    Write-Host ""
    Write-Host "오류: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    $zip.Dispose()
}
