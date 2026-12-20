using Microsoft.Data.Sqlite;
using System.Security.Cryptography;
using SQLitePCL;
using System.Text.RegularExpressions;

namespace TunHotspot.Core;

public sealed class ToolboxStore
{
    public string Root { get; }
    private readonly string _connection;
    public ToolboxStore(string root) : this(root, false) { }
    public ToolboxStore(string root, bool verifyIntegrity)
    {
        Root = Path.GetFullPath(root);
        Directory.CreateDirectory(Root);
        // Resolve once so .db, journal and maintenance leases use one namespace.
        Root = KumiryoPrivateFiles.Physical(Root);
        // Closing each operation also closes its file handle. An offline repair must
        // never leave a pooled connection pointing at a replaced database generation.
        _connection = new SqliteConnectionStringBuilder { DataSource = Path.Combine(Root, "toolbox.db"), DefaultTimeout = 10, Pooling = false }.ToString();
        // Check a future schema through a read-only connection before WAL or DDL changes.
        bool existing = File.Exists(Path.Combine(Root, "toolbox.db"));
        if (existing)
        {
            for(int retry=0;;retry++)
            {
                try{ProbeExisting(verifyIntegrity);break;}
                catch(SqliteException ex)when(ex.SqliteExtendedErrorCode==776&&retry<50)
                {
                    try{RecoverInterruptedTransaction();}
                    catch(IOException locked)when(retry<50&&SharingConflict(locked)){Thread.Sleep(100);continue;}
                }
                catch(IOException locked)when(retry<50&&SharingConflict(locked)){Thread.Sleep(100);}
            }
        }
        using var db = Open();
        using var command = db.CreateCommand();
        if (!existing)
        {
            command.CommandText = "PRAGMA auto_vacuum=INCREMENTAL";
            command.ExecuteNonQuery();
        }
        command.CommandText = """
            PRAGMA journal_mode=DELETE;
            CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS snapshots (id TEXT PRIMARY KEY, time TEXT NOT NULL, hash TEXT NOT NULL, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS watches (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS alerts (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, time TEXT NOT NULL, data TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS event_time ON events(time);
            CREATE TABLE IF NOT EXISTS monitor_gap_outbox (
                event_id TEXT PRIMARY KEY, name TEXT NOT NULL, detail TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS event_usage (
                id INTEGER PRIMARY KEY CHECK(id = 1), bytes INTEGER NOT NULL, pending_through INTEGER NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS event_bytes_insert AFTER INSERT ON events BEGIN
                UPDATE event_usage SET bytes = bytes + octet_length(NEW.data) WHERE NEW.rowid > pending_through;
            END;
            CREATE TRIGGER IF NOT EXISTS event_bytes_delete AFTER DELETE ON events BEGIN
                UPDATE event_usage SET bytes = bytes - octet_length(OLD.data) WHERE OLD.rowid > pending_through;
            END;
            CREATE TRIGGER IF NOT EXISTS event_bytes_update AFTER UPDATE OF data ON events BEGIN
                UPDATE event_usage SET bytes = bytes + octet_length(NEW.data) - octet_length(OLD.data)
                WHERE NEW.rowid > pending_through;
            END;
            INSERT OR IGNORE INTO event_usage VALUES(1, 0, COALESCE((SELECT MAX(rowid) FROM events), 0));
            CREATE TABLE IF NOT EXISTS pending (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS pending_ignore (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS batches (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS decisions (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS control_history (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS decision_history (id TEXT PRIMARY KEY, entryId TEXT NOT NULL, time TEXT NOT NULL, data TEXT NOT NULL);
            """;
        command.ExecuteNonQuery();
        command.CommandText = SnapshotHistory.Schema;
        command.ExecuteNonQuery();
        var version = Get<string>("schema");
        if (version is not null && version != "1") throw new InvalidDataException("数据库版本不兼容，未修改现有数据。");
        Set("schema", "1");
        bool overCapacity;
        using (var transaction = db.BeginTransaction())
        {
            overCapacity = SnapshotHistory.TrimCapacity(db, transaction);
            transaction.Commit();
        }
        if (overCapacity) ReclaimSnapshotPages(db, all: true);
    }
    private void ProbeExisting(bool verifyIntegrity)
    {
        using var probe=Connect(new SqliteConnectionStringBuilder{DataSource=Path.Combine(Root,"toolbox.db"),Mode=SqliteOpenMode.ReadOnly,Pooling=false}.ToString());
        using var check=probe.CreateCommand();
        if(verifyIntegrity){check.CommandText="PRAGMA quick_check(1)";if(check.ExecuteScalar() as string!="ok")throw new SqliteException("本地数据库完整性检查未通过，已停止加载并保留原文件。",11);}
        check.CommandText="SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='metadata'";
        if(Convert.ToInt64(check.ExecuteScalar())>0)
        {check.CommandText="SELECT value FROM metadata WHERE key='schema'";string? schema=check.ExecuteScalar() as string;if(schema is not null&&Contract.Decode<string>(schema)!="1")throw new InvalidDataException("数据库版本不兼容，未写入应用数据。");}
        else{check.CommandText="SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'";if(Convert.ToInt64(check.ExecuteScalar())>0)throw new InvalidDataException("数据库结构未知，未写入应用数据。");}
    }
    private void RecoverInterruptedTransaction()
    {
        using var lease=new FileStream(MaintenanceFile(Root),FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None);
        string path=Path.Combine(Root,"toolbox.db"),journal=path+"-journal";
        // A simultaneous client may already have finished the native recovery.
        // The caller always reruns the complete read-only probe afterward.
        if(!File.Exists(journal)||new FileInfo(journal).Length<512)return;
        using(var guard=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.None)){}
        string archive=Path.Combine(Root,"transaction-recovery",DateTimeOffset.UtcNow.ToString("yyyyMMdd-HHmmss")+"-"+Guid.NewGuid().ToString("N"));KumiryoPrivateFiles.Directory(archive);
        foreach(string suffix in new[]{"","-journal","-wal","-shm"})if(File.Exists(path+suffix))File.Copy(path+suffix,Path.Combine(archive,"toolbox.db"+suffix));
        // This connection does not perform DDL or application writes. SQLite
        // itself rolls back the interrupted transaction before reading schema.
        using(var db=new SqliteConnection(new SqliteConnectionStringBuilder{DataSource=path,Mode=SqliteOpenMode.ReadWrite,Pooling=false,DefaultTimeout=10}.ToString()))
        {db.Open();using var read=db.CreateCommand();read.CommandText="SELECT COUNT(*) FROM sqlite_master";read.ExecuteScalar();}
        new DiagnosticLog(Root).Event("数据库","警告","已恢复异常退出遗留的未提交事务","数据库及旁日志原件已成套归档："+archive+"；随后重新核验完整性及结构，未创建空库。");
    }
    private static bool SharingConflict(Exception error)=>error is IOException&&((error.HResult&0xffff) is 32 or 33||error.InnerException is Exception inner&&SharingConflict(inner));
    public static string MaintenanceFile(string root) => Path.Combine(Path.GetFullPath(root), "toolbox-maintenance.lock");
    private SqliteConnection Connect(string connection)
    {
        FileStream lease;
        try { lease = new(MaintenanceFile(Root), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite); }
        catch (IOException ex) { throw new IOException("启动数据库正在离线维护，请等待维护完成后重新核验；未写入数据库。", ex); }
        var db = new SqliteConnection(connection);
        db.StateChange += (_, e) => { if (e.CurrentState == System.Data.ConnectionState.Closed) lease.Dispose(); };
        try
        {
            db.Open();
            if (!connection.Contains("Mode=ReadOnly", StringComparison.OrdinalIgnoreCase))
            {
                using var safety = db.CreateCommand();
                safety.CommandText = "PRAGMA synchronous=FULL; PRAGMA busy_timeout=10000;";
                safety.ExecuteNonQuery();
            }
            return db;
        }
        catch { db.Dispose(); lease.Dispose(); throw; }
    }
    private SqliteConnection Open() => Connect(_connection);
    public string CreateVerifiedBackup() => CreateVerifiedBackup(default);
    public string CreateVerifiedBackup(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        using var gate=new Mutex(false,@"Local\TunHotspot.Backup."+Contract.Hash(Root.ToUpperInvariant())[..20]);
        bool held;try{held=gate.WaitOne(0);}catch(AbandonedMutexException){held=true;}
        if(!held)throw new IOException("另一进程正在生成数据库备份，请稍后重试。");
        string? partial = null;
        try
        {
            string folder = Path.Combine(Root, "database-backups");
            KumiryoPrivateFiles.Directory(folder);
            string target = Path.Combine(folder, $"toolbox-{DateTimeOffset.UtcNow:yyyyMMdd-HHmmss}-{Guid.NewGuid():N}.db");
            partial = Path.Combine(folder, $"partial-{Guid.NewGuid():N}.db");
            using (var source = Open())
            using (var backup = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = partial, Pooling = false }.ToString()))
            {
                backup.Open();
                if (cancellationToken.CanBeCanceled) CopyBackupPages(source, backup, cancellationToken);
                else source.BackupDatabase(backup);
                using var check = backup.CreateCommand();
                check.CommandText = "PRAGMA integrity_check";
                if (cancellationToken.CanBeCanceled)
                    raw.sqlite3_progress_handler(backup.Handle!, 1000, _ => cancellationToken.IsCancellationRequested ? 1 : 0, null);
                try
                {
                    if (check.ExecuteScalar() as string != "ok")
                        throw new InvalidDataException("备份完整性检查失败，未将其列为可恢复备份。");
                }
                finally
                {
                    if (cancellationToken.CanBeCanceled)
                        raw.sqlite3_progress_handler(backup.Handle!, 0, null, null);
                }
                check.CommandText = "PRAGMA journal_mode=DELETE";
                check.ExecuteNonQuery();
            }
            cancellationToken.ThrowIfCancellationRequested();
            File.Move(partial, target);
            partial = null;
            new DiagnosticLog(Root).Event("数据库", "信息", "已生成并核验数据库备份", Path.GetFileName(target));
            foreach (string old in Directory.GetFiles(folder, "toolbox-*.db").Where(path => !path.Equals(target, StringComparison.OrdinalIgnoreCase)))
                try { File.Delete(old); } catch (IOException) { }
            return target;
        }
        catch (SqliteException) when (cancellationToken.IsCancellationRequested)
        {
            throw new OperationCanceledException(cancellationToken);
        }
        finally
        {
            try { if (partial is not null) File.Delete(partial); }
            catch (IOException) { }
            finally { gate.ReleaseMutex(); }
        }
    }
    // Before-update recovery is independent of manual backups and snapshot history.
    // Retain the current verified point even if that one file exceeds the total budget.
    private const long UpdateBackupBudget = 1L << 30;
    private const int UpdateBackupCount = 2;
    private static readonly Regex UpdateBackupName = new(
        @"^before-update-[0-9]{8}-[0-9]{6}-(?:[a-f0-9]{32}|(?<generation>[a-f0-9]{32})-(?<digest>[A-F0-9]{64}))\.db\z",
        RegexOptions.CultureInvariant);

    public static string PrepareComponentUpdate(string root, string version) =>
        PrepareComponentUpdate(root, version, UpdateBackupBudget);

    internal static string PrepareComponentUpdate(string root, string version, long budget, long? availableBytes = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(version);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(budget);
        KumiryoPrivateFiles.NoLinks(root);
        root = KumiryoPrivateFiles.Physical(root);
        string sourcePath = Path.Combine(root, "toolbox.db");
        KumiryoPrivateFiles.NoLinks(sourcePath);
        KumiryoPrivateFiles.NoLinks(MaintenanceFile(root));
        using var lease = new FileStream(MaintenanceFile(root), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        // Do not construct ToolboxStore here. Even a successful open can change schema
        // and prune history. A closed DELETE-mode database is a standalone rollback image.
        using var original = new FileStream(sourcePath, FileMode.Open, FileAccess.Read, FileShare.Read);
        if (HasSidecar(sourcePath)) throw new IOException("升级前仍有数据库旁日志，已保留原件并停止备份。");
        if (!IsToolboxDatabase(sourcePath))
            throw new InvalidDataException("升级前数据库结构、版本或完整性校验失败，未执行迁移。");
        string digest = Convert.ToHexString(SHA256.HashData(original));
        string generation = Contract.Hash(version + "\n" + digest)[..32];
        var candidates = new DirectoryInfo(root).EnumerateFiles("before-update-*.db")
            .Where(file => UpdateBackupName.IsMatch(file.Name) && (file.Attributes & FileAttributes.ReparsePoint) == 0)
            .OrderByDescending(file => file.LastWriteTimeUtc).ThenByDescending(file => file.Name, StringComparer.Ordinal).ToList();
        var existing = candidates.FirstOrDefault(file =>
            file.Name.EndsWith($"-{generation}-{digest}.db", StringComparison.Ordinal) && ValidUpdateBackup(file, digest));
        if (existing is not null)
        {
            RotateUpdateBackups(existing, candidates, budget);
            return existing.FullName;
        }

        long free = availableBytes ?? new DriveInfo(Path.GetPathRoot(root)!).AvailableFreeSpace;
        if (free - original.Length < 64L * 1024 * 1024)
            throw new IOException("可用空间不足以安全建立升级前备份，已保留原数据库与已有恢复点。");

        string partial = Path.Combine(root, $"before-update-{Guid.NewGuid():N}.partial");
        bool created = false;
        try
        {
            using (var output = new FileStream(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                created = true;
                original.Position = 0;
                original.CopyTo(output);
                output.Flush(true);
            }
            if (!ValidUpdateBackup(new FileInfo(partial), digest))
                throw new InvalidDataException("升级前备份未通过内容、数据库完整性或版本校验，保留已有恢复点。");
            string path = Path.Combine(root, $"before-update-{DateTimeOffset.UtcNow:yyyyMMdd-HHmmss}-{generation}-{digest}.db");
            File.Move(partial, path);
            created = false;
            RotateUpdateBackups(new FileInfo(path), candidates, budget);
            return path;
        }
        finally
        {
            if (created) File.Delete(partial);
        }
    }

    private static bool HasSidecar(string path) =>
        File.Exists(path + "-journal") || File.Exists(path + "-wal") || File.Exists(path + "-shm");

    private static bool IsToolboxDatabase(string path)
    {
        using var db = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = path, Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ToString());
        db.Open();
        using var check = db.CreateCommand();
        check.CommandText = "PRAGMA journal_mode";
        if (check.ExecuteScalar() as string != "delete") return false;
        // Verify stable v1 table/column signatures, without requiring later snapshot or usage tables.
        check.CommandText = """
            WITH required(name, columns) AS (VALUES
                ('metadata','key,value'), ('events','id,time,data'), ('snapshots','id,time,hash,data'),
                ('alerts','id,data'), ('watches','id,data'), ('control_history','id,data'))
            SELECT COUNT(*) FROM required r JOIN sqlite_schema s ON s.type='table' AND s.name=r.name
            WHERE (SELECT group_concat(name, ',' ORDER BY cid) FROM pragma_table_info(r.name))=r.columns
            """;
        if ((long)check.ExecuteScalar()! != 6) return false;
        check.CommandText = "SELECT value FROM metadata WHERE key='schema'";
        if (check.ExecuteScalar() as string != Contract.Encode("1")) return false;
        check.CommandText = "PRAGMA integrity_check";
        return check.ExecuteScalar() as string == "ok";
    }

    private static bool ValidUpdateBackup(FileInfo file, string digest)
    {
        try
        {
            KumiryoPrivateFiles.NoLinks(file.FullName);
            if (HasSidecar(file.FullName) || file.Length == 0) return false;
            using var stream = File.OpenRead(file.FullName);
            return Convert.ToHexString(SHA256.HashData(stream)) == digest && IsToolboxDatabase(file.FullName);
        }
        catch (Exception error) when (error is SqliteException or IOException or UnauthorizedAccessException) { return false; }
    }

    private static void RotateUpdateBackups(FileInfo current, List<FileInfo> candidates, long budget)
    {
        long retained = current.Length;
        int copies = 1, skipped = 0;
        long unknownBytes = 0;
        foreach (var prior in candidates)
        {
            if (prior.FullName.Equals(current.FullName, StringComparison.OrdinalIgnoreCase)) continue;
            var digest = UpdateBackupName.Match(prior.Name).Groups["digest"];
            // No ownership proof was recorded with legacy GUID names, even for valid SQLite files.
            if (!digest.Success || !ValidUpdateBackup(prior, digest.Value))
            {
                skipped++;
                unknownBytes += prior.Length;
                continue;
            }
            if (copies < UpdateBackupCount && prior.Length <= budget - retained)
            {
                retained += prior.Length;
                copies++;
                continue;
            }
            try { KumiryoPrivateFiles.NoLinks(prior.FullName); prior.Delete(); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                skipped++;
                unknownBytes += prior.Length;
            }
        }
        if (skipped > 0 || retained > budget)
            new DiagnosticLog(current.DirectoryName!).Event("数据库", "警告", "升级前备份保留情况",
                $"已核验保留 {copies} 份，未确认归属或无法清理 {skipped} 份。超出预算 {Math.Max(0, retained + unknownBytes - budget)} 字节。");
    }

    private static void CopyBackupPages(SqliteConnection source, SqliteConnection backup, CancellationToken cancellationToken)
    {
        using var copy = raw.sqlite3_backup_init(backup.Handle!, "main", source.Handle!, "main");
        if (copy.IsInvalid)
            SqliteException.ThrowExceptionForRC(raw.sqlite3_errcode(backup.Handle!), backup.Handle);
        int result;
        do
        {
            cancellationToken.ThrowIfCancellationRequested();
            result = raw.sqlite3_backup_step(copy, 64);
        } while (result == raw.SQLITE_OK);
        SqliteException.ThrowExceptionForRC(result, backup.Handle);
    }
    private void Execute(string sql, params (string Key, object? Value)[] values)
    {
        using var db = Open(); using var c = db.CreateCommand(); c.CommandText = sql;
        foreach (var (key, value) in values) c.Parameters.AddWithValue(key, value ?? DBNull.Value);
        c.ExecuteNonQuery();
    }
    private List<string> Query(string sql, params (string Key, object? Value)[] values)
    {
        using var db = Open(); using var c = db.CreateCommand(); c.CommandText = sql;
        foreach (var (key, value) in values) c.Parameters.AddWithValue(key, value ?? DBNull.Value);
        using var r = c.ExecuteReader(); var output = new List<string>();
        while (r.Read()) output.Add(r.GetString(0)); return output;
    }
    public T? Get<T>(string key)
    {
        var raw = Query("SELECT value FROM metadata WHERE key=$key", ("$key", key)).FirstOrDefault();
        return raw is null ? default : Contract.Decode<T>(raw);
    }
    public void Set<T>(string key, T value) => Execute("INSERT INTO metadata VALUES($key,$value) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ("$key", key), ("$value", Contract.Encode(value)));
    public ScanSnapshot? Latest { get { var snapshot=Get<ScanSnapshot>("latest");if(snapshot is not null){AttachNotes(snapshot);AttachOrigins(snapshot);}return snapshot; } }
    public void AttachOrigins(ScanSnapshot snapshot)
    {
        var marks=Query("SELECT value FROM metadata WHERE key LIKE 'origin:%'").Select(Contract.Decode<CreationOriginMark>).ToLookup(x=>x.EntryId);
        foreach(var entry in snapshot.Entries)entry.CreationMarks=marks[entry.Id].ToList();
    }
    public void SaveOrigin(StartupEntry entry,string agent,string state,string evidence)
    {
        if(!CreationOrigins.Agents.Contains(agent)||state is not ("用户确认" or "已排除" or "清除标记")||evidence.Length>2000||entry.Id.Length!=64)throw new InvalidDataException("来源标记无效。");
        string key="origin:"+entry.Id+":"+agent;
        if(state=="清除标记")Execute("DELETE FROM metadata WHERE key=$key",("$key",key));
        else{if(string.IsNullOrWhiteSpace(evidence))throw new InvalidDataException("请填写确认或排除的依据。");Set(key,new CreationOriginMark(entry.Id,agent,state,evidence,CreationOrigins.TargetKey(entry),DateTimeOffset.UtcNow));}
        AddEvents([new(){Kind="来源标记",Name=entry.Name,Source=agent,Detail=state+"；"+evidence}]);
    }
    private void AttachNotes(ScanSnapshot snapshot)
    {
        var notes=Query("SELECT value FROM metadata WHERE key LIKE 'note:%'").Select(Contract.Decode<PersonalNote>).ToDictionary(x=>x.EntryId,x=>x.Text);
        foreach(var entry in snapshot.Entries)entry.UserNote=notes.GetValueOrDefault(entry.Id,"");
    }
    public void SaveNote(string entryId,string text)
    {if(entryId.Length!=64||text.Length>2000)throw new InvalidDataException("用途备注长度无效。");Set("note:"+entryId,new PersonalNote(entryId,text));Enqueue(entryId);}
    public UserSettings Settings { get => Get<UserSettings>("settings") ?? new(); set => Set("settings", value); }
    public List<WatchRule> Watches => Query("SELECT data FROM watches").Select(Contract.Decode<WatchRule>).ToList();
    public List<AlertEvent> Alerts => Query("SELECT data FROM alerts").Select(Contract.Decode<AlertEvent>).OrderByDescending(x => x.LastSeen).ToList();
    public List<ObservedEvent> Events(int limit = 1000) => Query("SELECT data FROM events ORDER BY time DESC LIMIT $limit", ("$limit", Math.Clamp(limit, 1, 5000))).Select(Contract.Decode<ObservedEvent>).ToList();
    public List<string> Pending => Query("SELECT id FROM pending");
    public List<SnapshotSummary> History => Query("""
        SELECT json_object('id',id,'time',time,'count',entry_count)
        FROM (
            SELECT id,time,entry_count FROM snapshot_revisions
            UNION ALL
            SELECT id,time,json_array_length(data,'$.entries') FROM
                (SELECT id,time,data FROM snapshots ORDER BY time DESC LIMIT 200)
        )
        ORDER BY time DESC LIMIT 200
        """).Select(Contract.Decode<SnapshotSummary>).ToList();

    public ScanSnapshot? GetSnapshot(string id)
    {
        using var db = Open();
        return SnapshotHistory.Read(db, id)
            ?? Query("SELECT data FROM snapshots WHERE id=$id", ("$id", id)).Select(Contract.Decode<ScanSnapshot>).FirstOrDefault();
    }

    public void Enqueue(string id) => Execute("DELETE FROM pending_ignore WHERE id=$id; INSERT OR IGNORE INTO pending VALUES($id)", ("$id", id));
    public void RemovePending(string id)
    {var entry=Latest?.Entries.FirstOrDefault(x=>x.Id==id);if(entry is not null)Execute("INSERT INTO pending_ignore VALUES($id,$fingerprint) ON CONFLICT(id) DO UPDATE SET fingerprint=excluded.fingerprint",("$id",id),("$fingerprint",entry.Fingerprint));Execute("DELETE FROM pending WHERE id=$id",("$id",id));}
    public List<StartupControlRecord> Controls=>Query("SELECT data FROM control_history").Select(Contract.Decode<StartupControlRecord>).OrderByDescending(x=>x.Created).ToList();
    public void SaveControl(StartupControlRecord record)=>Execute("INSERT INTO control_history VALUES($id,$data) ON CONFLICT(id) DO UPDATE SET data=excluded.data",("$id",record.Id),("$data",Contract.Encode(record)));
    public ScanSnapshot? MergeControlEntry(StartupEntry entry)
    {
        var snapshot=Latest;if(snapshot is null)return null;snapshot.Id=Guid.NewGuid().ToString("N");
        snapshot.Entries.RemoveAll(x=>x.Id==entry.Id);snapshot.Entries.Add(entry);
        snapshot.BootObservation="已合入单项管理员复核结果；其他条目仍对应各自的观察时刻。";
        SaveSnapshot(snapshot);return snapshot;
    }
    public int ReconcilePending(ScanSnapshot? snapshot=null)
    {
        snapshot??=Latest;if(snapshot is null)return 0;
        var decisions=Decisions.ToDictionary(x=>x.EntryId);int added=0;var pending=Pending.ToHashSet();
        var ignored=Query("SELECT json_object('entryId',id,'text',fingerprint) FROM pending_ignore").Select(Contract.Decode<PersonalNote>).ToDictionary(x=>x.EntryId,x=>x.Text);
        foreach(var e in snapshot.Entries)
        {
            bool valid=decisions.TryGetValue(e.Id,out var decision)&&e.MatchesFingerprint(decision.Fingerprint);
            if((valid?decision!.Advice:e.Advice)=="待分析"&&(!ignored.TryGetValue(e.Id,out string? fingerprint)||!e.MatchesFingerprint(fingerprint))&&pending.Add(e.Id)){Enqueue(e.Id);added++;}
        }
        return added;
    }
    public void SaveWatch(WatchRule rule)
    {
        if (rule.EntryId.Length != 64 || rule.Expected.Length > 300 || rule.Name.Length > 1024) throw new InvalidDataException("关注规则无效。");
        Execute("INSERT INTO watches VALUES($id,$data) ON CONFLICT(id) DO UPDATE SET data=excluded.data", ("$id", rule.EntryId), ("$data", Contract.Encode(rule)));
    }
    public void RemoveWatch(string id) => Execute("DELETE FROM watches WHERE id=$id", ("$id", id));
    private const string UpsertAlert = "INSERT INTO alerts VALUES($id,$data) ON CONFLICT(id) DO UPDATE SET data=excluded.data";
    public void SaveAlert(AlertEvent alert) => Execute(UpsertAlert, ("$id", alert.Id), ("$data", Contract.Encode(alert)));
    // Consume one record per transaction. The alert increment and acknowledgement
    // either both commit or both roll back, even if another writer is recovering.
    internal void FlushMonitorGaps(Action<int>? reportPending = null)
    {
        using var db = Open();
        LimitEventLockWait(db);
        using var command = db.CreateCommand();
        command.CommandText = "SELECT COUNT(*) FROM monitor_gap_outbox";
        int pending = checked((int)(long)command.ExecuteScalar()!);
        reportPending?.Invoke(pending);
        for (int i = 0; i < pending; i++)
        {
            using var tx = db.BeginTransaction();
            command.Transaction = tx;
            command.CommandText = "SELECT event_id,name,detail FROM monitor_gap_outbox ORDER BY rowid LIMIT 1";
            string id, name, detail;
            using (var row = command.ExecuteReader())
            {
                if (!row.Read()) return;
                id = row.GetString(0);
                name = row.GetString(1);
                detail = row.GetString(2);
            }
            SaveMonitorGap(db, tx, name, detail);
            command.CommandText = "DELETE FROM monitor_gap_outbox WHERE event_id=$id";
            command.Parameters.AddWithValue("$id", id);
            if (command.ExecuteNonQuery() != 1) throw new InvalidDataException("监测缺口待写记录已变化。");
            command.Parameters.Clear();
            tx.Commit();
            reportPending?.Invoke(pending - i - 1);
        }
    }

    private static void SaveMonitorGap(SqliteConnection db, SqliteTransaction tx, string name, string detail)
    {
        using var command = db.CreateCommand();
        command.Transaction = tx;
        command.CommandText = "SELECT data FROM alerts";
        string key = Contract.Hash("monitor|" + name);
        AlertEvent? alert = null;
        using (var reader = command.ExecuteReader())
        {
            while (reader.Read())
            {
                var existing = Contract.Decode<AlertEvent>(reader.GetString(0));
                if (existing.EntryId == key && !existing.Resolved && existing.Actual == detail &&
                    (alert is null || existing.LastSeen > alert.LastSeen)) alert = existing;
            }
        }
        if (alert is null) alert = new() { EntryId = key, Title = "监测覆盖需要核实：" + name,
            Expected = "采集链路可用", Actual = detail, Evidence = "监测故障记录，不表示其他软件修改了启动配置。" };
        else { alert.LastSeen = DateTimeOffset.UtcNow; alert.Count++; }
        command.CommandText = UpsertAlert;
        command.Parameters.AddWithValue("$id", alert.Id);
        command.Parameters.AddWithValue("$data", Contract.Encode(alert));
        if (command.ExecuteNonQuery() != 1) throw new InvalidDataException("监测缺口告警未保存。");
    }

    public void MergeRemoteAlerts(IEnumerable<AlertEvent> alerts)
    {
        var incoming = alerts.ToList();
        if (incoming.Count == 0) return;

        using var db = Open();
        using var read = db.CreateCommand();
        read.CommandText = "SELECT data FROM alerts WHERE id=$id";
        var readId = read.Parameters.Add("$id", SqliteType.Text);
        (string? Before, string After) ReadMerge(AlertEvent alert)
        {
            readId.Value = alert.Id;
            var before = read.ExecuteScalar() as string;
            if (before is not null)
            {
                var old = Contract.Decode<AlertEvent>(before);
                alert.Delivery = old.Delivery;
                alert.IsRead = old.IsRead;
            }
            return (before, Contract.Encode(alert));
        }

        // Status polling usually returns the same history. Avoid taking a write lock for it.
        if (!incoming.Any(alert => { var merge = ReadMerge(alert); return merge.Before != merge.After; })) return;

        using var tx = db.BeginTransaction();
        read.Transaction = tx;
        using var write = db.CreateCommand();
        write.Transaction = tx;
        write.CommandText = UpsertAlert;
        var writeId = write.Parameters.Add("$id", SqliteType.Text);
        var data = write.Parameters.Add("$data", SqliteType.Text);
        foreach (var alert in incoming)
        {
            // Re-read under the writer lock to preserve concurrent local notification changes.
            var merge = ReadMerge(alert);
            if (merge.Before == merge.After) continue;
            writeId.Value = alert.Id;
            data.Value = merge.After;
            write.ExecuteNonQuery();
        }
        tx.Commit();
    }
    public void SaveSnapshot(ScanSnapshot snapshot)
    {
        if (snapshot.Protocol != Contract.Version || snapshot.DeviceId != Contract.DeviceId) throw new InvalidDataException("快照不属于本机或协议不兼容。");
        if(snapshot.Cancelled){Set("lastCancelledScan",new{snapshot.Id,snapshot.Started,snapshot.Finished,snapshot.Privilege});AddEvents([new(){Kind="扫描取消",Name="配置采集",Detail="未将部分结果发布为新的当前基线。"}]);return;}
        AttachNotes(snapshot);
        AttachOrigins(snapshot);
        var previous = Latest;
        if (previous is not null)
        {
            var ids = snapshot.Entries.Select(x => x.Id).ToHashSet();
            var successful = snapshot.Coverage.Where(x => x.Status == "成功").Select(x => x.Provider).ToHashSet();
            foreach (var old in previous.Entries.Where(x => !ids.Contains(x.Id) && !successful.Contains(x.Provider)))
            {
                var retained = Contract.Decode<StartupEntry>(Contract.Encode(old));
                retained.ObservationStatus = "保留上次结果，本次未确认";
                snapshot.Entries.Add(retained);
            }
        }
        using (var db = Open())
        using (var tx = db.BeginTransaction())
        {
            using var c = db.CreateCommand(); c.Transaction = tx;
            c.CommandText = "INSERT INTO metadata VALUES('latest',$data) ON CONFLICT(key) DO UPDATE SET value=excluded.value";
            c.Parameters.AddWithValue("$data", Contract.Encode(snapshot)); c.ExecuteNonQuery();
            bool overCapacity = (previous is null || previous.ConfigurationHash != snapshot.ConfigurationHash) &&
                SnapshotHistory.Write(db, tx, snapshot);
            tx.Commit();
            if (overCapacity) ReclaimSnapshotPages(db, all: true);
        }
        EvaluateWatches(snapshot);
        ReconcilePending(snapshot);
        if (previous is not null && !snapshot.Cancelled)
        {
            var before = previous.Entries.ToDictionary(x => x.Id);
            var after = snapshot.Entries.Select(x => x.Id).ToHashSet();
            var successful = snapshot.Coverage.Where(x => x.Status == "成功").Select(x => x.Provider).ToHashSet();
            foreach(var removed in previous.Entries.Where(x=>!after.Contains(x.Id)&&successful.Contains(x.Provider)))
            {RemovePending(removed.Id);AddEvents([new(){Kind="入口消失",Name=removed.Name,Source=removed.Provider,Detail=removed.OneShot?"一次性配置不再存在；不证明执行成功。":removed.Source}]);}
            foreach (var entry in snapshot.Entries)
            {
                if (!before.TryGetValue(entry.Id, out var old)) AddEvents([new() { Kind = "入口出现", Name = entry.Name, Source = entry.Provider, Detail = entry.Source }]);
                else if (old.ControlValue != entry.ControlValue || old.Command != entry.Command)
                    AddEvents([new() { Kind = "配置变化", Name = entry.Name, Source = entry.Provider, Detail = $"{old.ControlValue} → {entry.ControlValue}；{entry.Source}" }]);
            }
        }
    }
    public void EvaluateWatches(ScanSnapshot snapshot)
    {
        if (snapshot.Cancelled) return;
        var entries = snapshot.Entries.ToDictionary(x => x.Id);
        var complete = snapshot.Coverage.Where(x => x.Status == "成功").Select(x => x.Provider).ToHashSet();
        var alerts = Alerts;
        foreach (var rule in Watches)
        {
            if(snapshot.Started<rule.Created)continue;
            string actual;
            entries.TryGetValue(rule.EntryId, out var current);
            if (current is null)
            {
                if (!complete.Contains(rule.Provider) || rule.OneShot) continue;
                actual = "入口不存在";
            }
            else { if (current.ObservationStatus != "本次读取") continue; actual = current.ControlValue; if (actual is "" or "未知" or "状态未确认") continue; }
            var active = alerts.Where(x => x.EntryId == rule.EntryId && !x.Resolved).ToList();
            if (actual == rule.Expected)
            {
                foreach (var item in active) { item.Resolved = true; item.LastSeen = DateTimeOffset.UtcNow; SaveAlert(item); }
                continue;
            }
            var same = active.FirstOrDefault(x => x.Actual == actual);
            if (same is not null) { same.LastSeen = DateTimeOffset.UtcNow; same.Count++; SaveAlert(same); continue; }
            foreach (var item in active) { item.Resolved = true; SaveAlert(item); }
            SaveAlert(new() { EntryId = rule.EntryId, Title = $"{rule.Name} 偏离关注状态", Expected = rule.Expected, Actual = actual,
                Evidence = $"首次发现于 {snapshot.Finished.ToLocalTime():yyyy-MM-dd HH:mm:ss}；扫描 {snapshot.Id}；权限 {snapshot.Privilege}。修改来源及实际写入时刻未确认。\n{current?.Source}\n{current?.Command}" });
        }
    }
    internal const long EventCapacityBytes = 450L * 1024 * 1024;
    private const int EventTrimBatch = 512;

    public void AddEvents(IEnumerable<ObservedEvent> events) => AddEvents(events, EventCapacityBytes);

    internal const int EventBatchLimit = 300;

    // Imported events already carry their own remote alerts. Only live observations
    // create local reminders. The outbox survives event retention and process exit.
    internal void AddMonitorEvents(IReadOnlyList<ObservedEvent> events)
    {
        if (events.Count > EventBatchLimit) throw new ArgumentOutOfRangeException(nameof(events));
        AddEvents(events, EventCapacityBytes, monitor: true);
    }

    internal void AddEvents(IEnumerable<ObservedEvent> events, long capacity) =>
        AddEvents(events, capacity, monitor: false);

    private void AddEvents(IEnumerable<ObservedEvent> events, long capacity, bool monitor)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(capacity);
        using var db = Open();
        LimitEventLockWait(db);
        foreach (var batch in events.Chunk(EventBatchLimit))
        {
            using var tx = db.BeginTransaction();
            using var c = db.CreateCommand();
            c.Transaction = tx;
            c.CommandText = "INSERT OR IGNORE INTO events VALUES($id,$time,$data)";
            var id = c.Parameters.Add("$id", SqliteType.Text);
            var time = c.Parameters.Add("$time", SqliteType.Text);
            var data = c.Parameters.Add("$data", SqliteType.Text);
            using var enqueue = db.CreateCommand();
            enqueue.Transaction = tx;
            enqueue.CommandText = "INSERT INTO monitor_gap_outbox VALUES($event,$name,$detail)";
            int oversized = 0, queued = 0;
            foreach (var item in batch)
            {
                string text = Contract.Encode(item);
                if (System.Text.Encoding.UTF8.GetByteCount(text) > capacity) { oversized++; continue; }
                id.Value = item.Id;
                time.Value = item.Time.ToUniversalTime().ToString("O");
                data.Value = text;
                if (c.ExecuteNonQuery() != 1 || !monitor || item.Kind != "监测缺口") continue;
                enqueue.Parameters.AddWithValue("$event", item.Id);
                enqueue.Parameters.AddWithValue("$name", item.Name);
                enqueue.Parameters.AddWithValue("$detail", item.Detail);
                if (enqueue.ExecuteNonQuery() != 1) throw new InvalidDataException("监测缺口待写记录未保存。");
                enqueue.Parameters.Clear();
                queued++;
            }
            if (queued > 0)
            {
                // Bound the shared queue under the same SQLite write lock, including
                // simultaneous monitor processes. Retry after draining older records.
                c.CommandText = "SELECT COUNT(*) FROM monitor_gap_outbox";
                if ((long)c.ExecuteScalar()! > EventBatchLimit)
                    throw new IOException("监测缺口待写队列已满，请先处理此前的记录。");
            }
            bool more = TrimEventBatch(db, tx, capacity, oversized, foreground: true);
            tx.Commit();
            if (more) TrimEvents(db, capacity, default);
        }
    }

    // The cursor covers pre-upgrade rows only. Count a bounded suffix at a time under
    // the same write lock as the triggers, so a restart never double-counts a batch.
    private static bool TrimEventBatch(SqliteConnection db, SqliteTransaction tx, long capacity, int oversized = 0, bool foreground = false)
    {
        using var c = db.CreateCommand();
        c.Transaction = tx;
        c.CommandText = "SELECT pending_through FROM event_usage";
        long pending = (long)c.ExecuteScalar()!;
        if (pending > 0)
        {
            c.CommandText = """
                UPDATE event_usage SET (bytes,pending_through) = (
                    SELECT event_usage.bytes + COALESCE(SUM(size),0), COALESCE(MIN(n)-1,0)
                    FROM (SELECT rowid AS n, octet_length(data) AS size FROM events
                          WHERE rowid <= $end ORDER BY rowid DESC LIMIT 4096)
                )
                """;
            c.Parameters.AddWithValue("$end", pending);
            c.ExecuteNonQuery();
        }
        c.CommandText = "SELECT bytes FROM event_usage";
        long excess = (long)c.ExecuteScalar()! - capacity;
        int removed = 0;
        if (excess > 0)
        {
            c.CommandText = "SELECT octet_length(data) FROM events ORDER BY time,rowid LIMIT $batch";
            c.Parameters.AddWithValue("$batch", EventTrimBatch);
            using (var reader = c.ExecuteReader())
            {
                while (excess > 0 && reader.Read()) { excess -= reader.GetInt64(0); removed++; }
            }
            if (removed == 0) throw new InvalidDataException("事件容量统计与记录不一致，已停止本轮清理。");
            c.CommandText = "DELETE FROM events WHERE rowid IN (SELECT rowid FROM events ORDER BY time,rowid LIMIT $count)";
            c.Parameters.AddWithValue("$count", removed);
            c.ExecuteNonQuery();
        }
        if (oversized + removed > 0)
        {
            c.CommandText = "INSERT OR REPLACE INTO metadata VALUES('eventRetention',$message)";
            c.Parameters.AddWithValue("$message", Contract.Encode($"本批清理最旧事件 {removed} 条，跳过单条超限事件 {oversized} 条。长期告警不受影响。"));
            c.ExecuteNonQuery();
        }
        // Do not make a foreground write synchronously migrate the entire legacy log.
        // Startup maintenance drains the cursor; every writer also advances one slice.
        return pending > 0 ? !foreground : excess > 0;
    }

    private static void TrimEvents(SqliteConnection db, long capacity, CancellationToken token)
    {
        while (true)
        {
            token.ThrowIfCancellationRequested();
            using var tx = db.BeginTransaction();
            bool more = TrimEventBatch(db, tx, capacity);
            tx.Commit();
            if (!more) return;
        }
    }

    private static void LimitEventLockWait(SqliteConnection db)
    {
        db.DefaultTimeout = 1;
        using var command = db.CreateCommand();
        command.CommandText = "PRAGMA busy_timeout=500";
        command.ExecuteNonQuery();
    }

    internal void MaintainEvents(long capacity, CancellationToken token)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(capacity);
        token.ThrowIfCancellationRequested();
        using var db = Open();
        LimitEventLockWait(db);
        using var c = db.CreateCommand();
        c.CommandText = "DELETE FROM events WHERE rowid IN (SELECT rowid FROM events WHERE time < $time ORDER BY time,rowid LIMIT $batch)";
        c.Parameters.AddWithValue("$time", DateTimeOffset.UtcNow.AddDays(-7).ToString("O"));
        c.Parameters.AddWithValue("$batch", EventTrimBatch);
        while (c.ExecuteNonQuery() == EventTrimBatch) token.ThrowIfCancellationRequested();
        TrimEvents(db, capacity, token);
    }

    public void Maintain() => Maintain(default);
    internal void Maintain(CancellationToken token)
    {
        MaintainEvents(EventCapacityBytes, token);
        token.ThrowIfCancellationRequested();
        Execute("DELETE FROM snapshots WHERE time < $time", ("$time", DateTimeOffset.UtcNow.AddDays(-30).ToString("O")));
        using (var db = Open())
        {
            bool overCapacity;
            using (var transaction = db.BeginTransaction())
            {
                overCapacity = SnapshotHistory.Prune(db, transaction, keepRecent: false);
                transaction.Commit();
            }
            ReclaimSnapshotPages(db, all: overCapacity);
        }
        Set("lastMaintenanceUtc", DateTimeOffset.UtcNow);
    }
    private void ReclaimSnapshotPages(SqliteConnection db, bool all)
    {
        try
        {
            using var vacuum = db.CreateCommand();
            vacuum.CommandText = all ? "PRAGMA incremental_vacuum" : "PRAGMA incremental_vacuum(256)";
            using var progress = vacuum.ExecuteReader();
            while (progress.Read()) { }
        }
        catch (SqliteException error) when (error.SqliteErrorCode is 5 or 6)
        {
            // Trimming already committed. A concurrent reader can delay returning the pages to disk.
            new DiagnosticLog(Root).Record("回收快照空闲页", error);
        }
    }

    public static WatchRule Watch(StartupEntry entry) => new() { EntryId = entry.Id, Provider = entry.Provider, Name = entry.Name, Expected = entry.ControlValue, OwnerSid = entry.OwnerSid, OneShot = entry.OneShot };
    public AnalysisBatch CreateBatch()
    {
        var snapshot = Latest ?? throw new InvalidOperationException("请先完成扫描。");
        ReconcilePending(snapshot);
        var selected = Pending.ToHashSet(); var batch = new AnalysisBatch { SnapshotId = snapshot.Id };
        var reviewed=Decisions.ToDictionary(x=>x.EntryId);
        batch.Items = snapshot.Entries.Where(x => selected.Contains(x.Id)&&x.ObservationStatus=="本次读取").OrderBy(x=>reviewed.TryGetValue(x.Id,out var d)&&x.MatchesFingerprint(d.Fingerprint)?1:0).Take(100).Select(x => new AnalysisItem(x.Id, x.Fingerprint, Redact(x))).ToList();
        if (batch.Items.Count == 0) throw new InvalidOperationException("没有已重新确认的待分析条目；历史保留项目需要先重新扫描确认。");
        Execute("INSERT INTO batches VALUES($id,$data)", ("$id", batch.Id), ("$data", Contract.Encode(batch)));
        return batch;
    }
    public AnalysisBatch? GetBatch(string id) => Query("SELECT data FROM batches WHERE id=$id", ("$id", id)).Select(Contract.Decode<AnalysisBatch>).FirstOrDefault();
    public List<AnalysisDecision> Decisions => Query("SELECT data FROM decisions").Select(Contract.Decode<AnalysisDecision>).ToList();
    public void ApplyAnalysis(AnalysisResult result)
    {
        if (result.Protocol != Contract.Version || result.DeviceId != Contract.DeviceId) throw new InvalidDataException("分析结果不属于本机或协议不兼容。");
        // Reserve the writer before reading fingerprints so another process cannot change notes/latest between validation and commit.
        using var db = Open(); using var tx = db.BeginTransaction();
        var batch = GetBatch(result.BatchId) ?? throw new InvalidDataException("找不到对应分析批次。");
        var current = Latest?.Entries.ToDictionary(x => x.Id) ?? throw new InvalidOperationException("没有当前快照。");
        if (result.Decisions.Count is < 1 or > 100) throw new InvalidDataException("分析结果数量无效。");
        if (result.Decisions.Select(x => x.EntryId).Distinct().Count() != result.Decisions.Count) throw new InvalidDataException("结果含重复条目。");
        var advice = new[] { "建议保留", "按需保留", "可考虑取消", "需修复", "待分析" };
        foreach (var d in result.Decisions)
        {
            if (!batch.Items.Any(x => x.EntryId == d.EntryId && x.Fingerprint == d.Fingerprint) || !current.TryGetValue(d.EntryId, out var entry) || !entry.MatchesFingerprint(d.Fingerprint) || entry.ObservationStatus != "本次读取")
                throw new InvalidDataException("分析已过期或条目不匹配，请重新分析。");
            if (!advice.Contains(d.Advice) || d.Reason.Length is < 1 or > 4000 || d.Impact.Length > 4000 || !new[] { "高", "中", "低" }.Contains(d.Confidence)) throw new InvalidDataException("建议字段不符合协议。");
        }
        foreach (var d in result.Decisions)
        {
            using var c = db.CreateCommand(); c.Transaction = tx; c.CommandText = "INSERT INTO decisions VALUES($id,$data) ON CONFLICT(id) DO UPDATE SET data=excluded.data;"+(d.Advice=="待分析"?"INSERT OR IGNORE INTO pending VALUES($id)":"DELETE FROM pending WHERE id=$id");
            c.Parameters.AddWithValue("$id", d.EntryId); c.Parameters.AddWithValue("$data", Contract.Encode(d)); c.ExecuteNonQuery();
            c.Parameters.Clear(); c.CommandText = "INSERT OR IGNORE INTO decision_history VALUES($id,$entry,$time,$data)";
            c.Parameters.AddWithValue("$id", result.BatchId + ":" + d.EntryId); c.Parameters.AddWithValue("$entry", d.EntryId);
            c.Parameters.AddWithValue("$time", DateTimeOffset.UtcNow.ToString("O")); c.Parameters.AddWithValue("$data", Contract.Encode(d)); c.ExecuteNonQuery();
        }
        tx.Commit();
        Set("lastAnalysis", DateTimeOffset.UtcNow);
    }
    private static StartupEntry Redact(StartupEntry value)
    {
        var copy = Contract.Decode<StartupEntry>(Contract.Encode(value));
        static string Clean(string text)
        {
            var clean = Regex.Replace(text,
                """(?i)((?:--?|/)?(?:token|password|passwd|secret|api[_-]?key)\s*(?:=|:|\s)\s*)(?:"[^"]*"|'[^']*'|[^\s;,<]+)""",
                "$1[REDACTED]", RegexOptions.None, TimeSpan.FromSeconds(1));
            clean = Regex.Replace(clean, """(?i)(-EncodedCommand\s+)[A-Za-z0-9+/=]+""", "$1[ENCODED_CONTENT_OMITTED]", RegexOptions.None, TimeSpan.FromSeconds(1));
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return string.IsNullOrEmpty(home) ? clean : clean.Replace(home, "[USERPROFILE]", StringComparison.OrdinalIgnoreCase);
        }
        copy.Command = Clean(copy.Command);
        copy.UserNote=Clean(copy.UserNote);
        foreach (var key in copy.Configuration.Keys.ToList()) copy.Configuration[key] = Clean(copy.Configuration[key]);
        foreach (var key in copy.Evidence.Keys.ToList()) copy.Evidence[key] = Clean(copy.Evidence[key]);
        return copy;
    }
}
