using System.ComponentModel;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;

namespace TunHotspot.Core;

public sealed class DiagnosticRecord
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N")[..12];
    public DateTimeOffset Time { get; set; } = DateTimeOffset.UtcNow;
    public string Operation { get; set; } = "";
    public string Version { get; set; } = Contract.ProductVersion;
    public string Type { get; set; } = "";
    public string Code { get; set; } = "";
    public string Guidance { get; set; } = "";
    public string Details { get; set; } = "";
    public bool ReadRetryAllowed { get; set; }
    public string LogPath { get; set; } = "";
    public string StorageWarning { get; set; } = "";
    public string Category { get; set; } = "应用";
    public string Severity { get; set; } = "错误";
    public int ProcessId { get; set; } = Environment.ProcessId;
    public string Display => $"{Time.ToLocalTime():MM-dd HH:mm:ss} · {Severity} · {Category} · {Operation} · {Id}";
}

public sealed class DiagnosticLog(string root)
{
    private static readonly System.Collections.Concurrent.ConcurrentQueue<DiagnosticRecord> Memory = new();
    private const int FileLimit = 2500;
    private const long ByteLimit = 32L * 1024 * 1024;
    private static readonly Regex OwnedName = new(@"^[0-9]{8}-[0-9]{6}-[a-f0-9]{12}\.json\z", RegexOptions.CultureInvariant);
    private static readonly Dictionary<string, RotationWindow> RotationWindows = new(StringComparer.OrdinalIgnoreCase);
    private sealed class RotationWindow
    {
        public int Files;
        public long Bytes;
    }

    public static readonly string[] Categories=["应用","启动管理","数据库","热点","配置迁移","网络","托盘","通知","设置","权限","分析","系统控制"];
    public static readonly string[] Severities=["调试","信息","警告","错误","严重"];
    // Batch reservations are per process. Concurrent writers can briefly exceed these
    // directory targets; each sweep accounts for all visible owned files.
    private readonly int _maxFiles = FileLimit;
    private readonly long _maxBytes = ByteLimit;

    internal DiagnosticLog(string root, int maxFiles, long maxBytes) : this(root)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxFiles);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxBytes);
        _maxFiles = maxFiles;
        _maxBytes = maxBytes;
    }

    public string Folder { get; } = Path.Combine(Path.GetFullPath(root), "diagnostics");
    internal string FallbackFolder=>Path.Combine(Path.GetTempPath(),"TunHotspot-Diagnostics-"+Contract.Sid+"-"+Contract.Hash(Folder.ToUpperInvariant())[..12]);
    public static string Clean(string text)
    {
        bool truncated=text.Length>20000;if(truncated)text=text[..20000];
        text=Regex.Replace(text,"(?i)(https?://)[^\\s/@:]+:[^\\s/@]+@","$1[REDACTED]@",RegexOptions.None,TimeSpan.FromSeconds(1));
        text=Regex.Replace(text,"(?i)([?&](?:token|key|secret|password|access_token|refresh_token)=)[^\\s&#]+","$1[REDACTED]",RegexOptions.None,TimeSpan.FromSeconds(1));
        text = Regex.Replace(text, "(?i)((?:token|password|passwd|secret|authorization|api[_-]?key)(?:\\s*[=:]\\s*|\\s+))(?:\"[^\"]*\"|'[^']*'|(?:Bearer\\s+)?[^\\s&;,]+)", "$1[REDACTED]", RegexOptions.None, TimeSpan.FromSeconds(1));
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (home.Length > 0) text = text.Replace(home, "%USERPROFILE%", StringComparison.OrdinalIgnoreCase);
        return truncated ? text+"\n[已截断]" : text;
    }
    public DiagnosticRecord Record(string operation, Exception error, bool readRetryAllowed = false)
    {
        var item = new DiagnosticRecord { Operation = Clean(operation), Category=CategoryFor(operation), Type = error.GetType().Name, Code = $"0x{error.HResult:X8}", Details = Clean(error.ToString()), ReadRetryAllowed = readRetryAllowed };
        if(error is Win32Exception win32)item.Code=$"Windows {win32.NativeErrorCode} · {item.Code}";
        if(error is SqliteException sqlite)item.Code=$"SQLite {sqlite.SqliteErrorCode}/{sqlite.SqliteExtendedErrorCode} · {item.Code}";
        item.Guidance = error switch
        {
            SqliteException sql when sql.SqliteErrorCode is 11 or 26 => "数据库损坏或格式异常。已停止相关读写；保留原件与备份，重试仅重新核验，不会重置数据。",
            SqliteException sql when sql.SqliteErrorCode is 5 or 6 => "数据库正在被占用。等待当前操作结束后重试读取；不要手动删除 WAL 或日志文件。",
            UnauthorizedAccessException => "访问被拒绝。核对文件权限或使用功能提供的管理员核验；没有自动扩大权限。",
            Win32Exception native when native.NativeErrorCode == 1223 => "Windows 管理员授权已取消，未自动重试系统修改。",
            IOException => "文件或设备访问失败。检查剩余空间、文件是否被占用及路径是否仍可访问。",
            _ => "当前操作未完成。可查看详细日志；重新读取前先核对状态，系统修改需要重新预览确认。"
        };
        return Save(item);
    }
    public DiagnosticRecord Event(string category,string severity,string operation,string details="",string code="")
    {
        var item=new DiagnosticRecord{Category=category,Severity=severity,Operation=Clean(operation),Details=Clean(details),Code=Clean(code)};
        return Save(item);
    }
    public static string CategoryFor(string operation)
    {
        string value=operation.ToLowerInvariant();
        if(value.Contains("hotspot")||value.Contains("热点")||value.Contains("network-profile"))return "热点";
        if(value.Contains("kumiryo")||value.Contains("注入"))return "配置迁移";
        if(value.Contains("database")||value.Contains("数据库")||value.Contains("startup-data"))return "数据库";
        if(value.Contains("tray")||value.Contains("托盘"))return "托盘";
        if(value.Contains("notification")||value.Contains("通知"))return "通知";
        if(value.Contains("网络")||value.Contains("store-network"))return "网络";
        if(value.Contains("preferences")||value.Contains("font")||value.Contains("设置"))return "设置";
        if(value.Contains("scan")||value.Contains("snapshot")||value.Contains("monitor"))return "启动管理";
        if(value.Contains("control")||value.Contains("启停"))return "系统控制";
        return "应用";
    }
    private DiagnosticRecord Save(DiagnosticRecord item)
    {
        foreach (string folder in new[] { Folder, FallbackFolder })
        {
            try
            {
                KumiryoPrivateFiles.NoLinks(folder);
                KumiryoPrivateFiles.Directory(folder);
                item.LogPath = Path.Combine(folder, $"{item.Time:yyyyMMdd-HHmmss}-{item.Id}.json");
                string json = Contract.Encode(item);
                KumiryoPrivateFiles.Atomic(item.LogPath, json);
                try
                {
                    string warning = OnSaved(folder, item.LogPath, System.Text.Encoding.UTF8.GetByteCount(json));
                    if (warning.Length > 0)
                    {
                        item.StorageWarning += warning;
                        KumiryoPrivateFiles.Atomic(item.LogPath, Contract.Encode(item));
                    }
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
                {
                    // Never log a rotation failure into the same directory or duplicate a successful write.
                    item.StorageWarning = "日志已保存，旧日志清理未完成。";
                }
                return item;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or System.Security.SecurityException)
            { item.StorageWarning = "主日志目录不可写，已尝试备用目录。"; item.LogPath = ""; }
        }
        item.StorageWarning = "日志文件无法写入；本次仅保留在内存，请导出或复制错误信息。";
        Memory.Enqueue(item);while(Memory.Count>100)Memory.TryDequeue(out _);return item;
    }
    private string OnSaved(string folder, string current, int bytes)
    {
        RotationWindow window;
        lock (RotationWindows)
        {
            if (!RotationWindows.TryGetValue(folder, out var cached))
            {
                if (RotationWindows.Count >= 16) RotationWindows.Clear();
                RotationWindows[folder] = cached = new();
            }
            window = cached;
        }
        lock (window)
        {
            // Reserve space for a short burst without walking the directory on every log entry.
            if (--window.Files >= 0 && (window.Bytes -= bytes) >= 0) return "";
            int files = Math.Min(64, _maxFiles / 32);
            long reserve = Math.Min(2 * 1024 * 1024, _maxBytes / 16);
            window.Files = 0;
            string warning = Rotate(folder, current, _maxFiles - files, _maxBytes - reserve);
            if (warning.Length == 0)
            {
                window.Files = files;
                window.Bytes = reserve;
            }
            return warning;
        }
    }

    private static IEnumerable<FileInfo> LogFiles(string folder)
    {
        KumiryoPrivateFiles.NoLinks(folder);
        return new DirectoryInfo(folder).EnumerateFiles("*.json", new EnumerationOptions
        {
            AttributesToSkip = FileAttributes.ReparsePoint, RecurseSubdirectories = false, IgnoreInaccessible = false
        }).Where(file => OwnedName.IsMatch(file.Name));
    }

    private static DiagnosticRecord? ReadRecord(FileInfo file, bool requireOriginalPath, out bool inaccessible)
    {
        inaccessible = false;
        try
        {
            if (file.Length > 1024 * 1024) return null;
            var record = Contract.Decode<DiagnosticRecord>(KumiryoPrivateFiles.Read(file.FullName));
            if (file.Name != $"{record.Time:yyyyMMdd-HHmmss}-{record.Id}.json" ||
                requireOriginalPath && !file.FullName.Equals(record.LogPath, StringComparison.OrdinalIgnoreCase)) return null;
            if (!requireOriginalPath)
            {
                record.Operation = Clean(record.Operation);
                record.Code = Clean(record.Code);
            }
            return record;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        { inaccessible = true; return null; }
        catch (Exception ex) when (ex is System.Text.Json.JsonException or InvalidDataException or RegexMatchTimeoutException)
        { return null; }
    }

    internal static string Rotate(string folder, string current, int maxFiles, long maxBytes)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxFiles);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxBytes);
        int count = 0;
        long size = 0;
        foreach (var file in LogFiles(folder))
        {
            size += file.Length;
            if (++count > maxFiles || size > maxBytes) break;
        }
        if (count <= maxFiles && size <= maxBytes) return "";

        // Keep only the retention window in memory, even for a large legacy directory.
        var kept = new PriorityQueue<FileInfo, (int Priority, long Time)>();
        int blocked = 0;
        count = 0;
        var recent = DateTimeOffset.UtcNow.AddDays(-1);
        size = 0;
        foreach (var file in LogFiles(folder))
        {
            var record = ReadRecord(file, requireOriginalPath: true, out bool inaccessible);
            if (inaccessible) blocked++;
            else if (record is null) continue;
            else
            {
                bool latest = file.FullName.Equals(current, StringComparison.OrdinalIgnoreCase);
                bool important = record.Time >= recent && record.Severity is "错误" or "严重";
                kept.Enqueue(file, (latest ? 2 : important ? 1 : 0, record.Time.UtcTicks));
            }
            size += file.Length;
            count++;
            while ((count > maxFiles || size > maxBytes) && kept.TryDequeue(out var oldest, out _))
            {
                // A blocked file still consumes its slot. Continue with the next eligible
                // record. Never reinsert a blocked file into this sweep's eviction queue.
                if (oldest.FullName.Equals(current, StringComparison.OrdinalIgnoreCase)) continue;
                try
                {
                    long length = oldest.Length;
                    KumiryoPrivateFiles.NoLinks(oldest.FullName);
                    oldest.Delete();
                    count--;
                    size -= length;
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
                {
                    blocked++;
                }
            }
        }
        return blocked == 0 && count <= maxFiles && size <= maxBytes ? "" :
            $"旧日志清理受阻 {blocked} 份，仍超出轮转目标 {Math.Max(0, count - maxFiles)} 份、{Math.Max(0, size - maxBytes)} 字节。";
    }

    public IReadOnlyList<DiagnosticRecord> Recent(string? category=null,string? severity=null,string? search=null,int limit=500)
    {
        var result = new List<DiagnosticRecord>();
        foreach (string folder in new[] { Folder, FallbackFolder }.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            try
            {
                if (!Directory.Exists(folder)) continue;
                foreach (var file in LogFiles(folder).OrderByDescending(x => x.Name, StringComparer.Ordinal).Take(FileLimit))
                    if (ReadRecord(file, requireOriginalPath: false, out _) is { } record) result.Add(record);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
            { /* An inaccessible directory must not hide the other log source. */ }
        }
        return result.Concat(Memory).Where(x=>(category is null||x.Category==category)&&(severity is null||x.Severity==severity)&&(string.IsNullOrWhiteSpace(search)||$"{x.Operation} {x.Id} {x.Code} {x.Details}".Contains(search,StringComparison.OrdinalIgnoreCase))).DistinctBy(x=>x.Id).OrderByDescending(x=>x.Time).Take(Math.Clamp(limit,1,2500)).ToList();
    }
}
