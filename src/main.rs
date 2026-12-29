use std::{
    borrow::Cow,
    fs::File as StdFile,
    os::unix::fs::FileExt,
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail};
use clap::{Args, Parser, Subcommand, ValueEnum};
use futures::{StreamExt, stream::FuturesOrdered, stream::FuturesUnordered};
use russh::{
    cipher, client,
    keys::{PrivateKeyWithHashAlg, PublicKeyOrCertificate, load_secret_key},
};
use russh_sftp::{
    client::{Config as SftpConfig, RawSftpSession, SftpSession},
    protocol::{FileAttributes, OpenFlags, StatusCode},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Parser)]
#[command(about = "Benchmark russh + russh-sftp against an SSH server")]
struct Cli {
    #[command(flatten)]
    ssh: SshArgs,

    #[command(subcommand)]
    command: Command,
}

#[derive(Args)]
struct SshArgs {
    #[arg(short = 'l', long, default_value_t = whoami())]
    login_name: String,

    #[arg(short, long)]
    identity_file: PathBuf,

    #[arg(short, long, default_value_t = 22)]
    port: u16,

    #[arg(long, default_value = "localhost")]
    host: String,

    #[arg(long, value_enum, default_value_t = CipherChoice::Default)]
    cipher: CipherChoice,

    #[arg(long, default_value_t = 2 * 1024 * 1024)]
    window_size: u32,

    #[arg(long, default_value_t = 32 * 1024)]
    max_packet_size: u32,

    #[arg(long, default_value_t = 16)]
    in_flight: usize,

    #[arg(long, default_value_t = 102_400)]
    chunk_size: u32,
}

#[derive(Clone, Copy, ValueEnum)]
enum CipherChoice {
    Default,
    Chacha20,
    Aes256Gcm,
    Aes128Gcm,
}

#[derive(Clone, Copy, ValueEnum)]
enum TransferApi {
    /// Manually pipelined reads/writes on RawSftpSession, mirroring SwiftLibSSH's aio queue
    Raw,
    /// The high-level SftpSession File (AsyncRead/AsyncWrite)
    File,
}

#[derive(Subcommand)]
enum Command {
    /// Print server SFTP version, extensions and limits
    Info,
    Upload {
        src: PathBuf,
        dst: String,
        #[arg(long, value_enum, default_value_t = TransferApi::Raw)]
        api: TransferApi,
    },
    Download {
        src: String,
        dst: PathBuf,
        #[arg(long, value_enum, default_value_t = TransferApi::Raw)]
        api: TransferApi,
    },
    /// Create, list, stat, read and delete many small files
    SmallFiles {
        #[arg(long, default_value = "/tmp/russh-bench-small")]
        dir: String,
        #[arg(long, default_value_t = 1000)]
        count: usize,
        #[arg(long, default_value_t = 4096)]
        size: usize,
        #[arg(long, default_value_t = 1)]
        concurrency: usize,
    },
    /// Connect, wait for a signal file, then time how long a stat takes to fail
    Stall {
        ready_file: PathBuf,
        go_file: PathBuf,
        #[arg(long)]
        keepalive_secs: Option<u64>,
        #[arg(long, default_value_t = 10)]
        request_timeout_secs: u64,
    },
}

fn whoami() -> String {
    std::env::var("USER").unwrap_or_else(|_| "root".into())
}

struct AcceptAnyHostKey;

impl client::Handler for AcceptAnyHostKey {
    type Error = russh::Error;

    async fn check_server_key(&mut self, _key: &PublicKeyOrCertificate) -> Result<bool, Self::Error> {
        Ok(true)
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    match &cli.command {
        Command::Info => info(&cli.ssh).await,
        Command::Upload { src, dst, api } => upload(&cli.ssh, src, dst, *api).await,
        Command::Download { src, dst, api } => download(&cli.ssh, src, dst, *api).await,
        Command::SmallFiles { dir, count, size, concurrency } => {
            small_files(&cli.ssh, dir, *count, *size, *concurrency).await
        }
        Command::Stall { ready_file, go_file, keepalive_secs, request_timeout_secs } => {
            stall(&cli.ssh, ready_file, go_file, *keepalive_secs, *request_timeout_secs).await
        }
    }
}

// MARK: - Connection

fn sftp_config(ssh: &SshArgs) -> SftpConfig {
    SftpConfig {
        max_concurrent_reads: ssh.in_flight,
        max_concurrent_writes: ssh.in_flight,
        max_write_packet_len: ssh.chunk_size + 1024,
        ..SftpConfig::default()
    }
}

async fn connect(ssh: &SshArgs, keepalive: Option<Duration>) -> Result<client::Handle<AcceptAnyHostKey>> {
    let mut preferred = russh::Preferred::default();
    let cipher = match ssh.cipher {
        CipherChoice::Default => None,
        CipherChoice::Chacha20 => Some(cipher::CHACHA20_POLY1305),
        CipherChoice::Aes256Gcm => Some(cipher::AES_256_GCM),
        CipherChoice::Aes128Gcm => Some(cipher::AES_128_GCM),
    };
    if let Some(cipher) = cipher {
        preferred.cipher = Cow::Owned(vec![cipher]);
    }

    let config = client::Config {
        window_size: ssh.window_size,
        maximum_packet_size: ssh.max_packet_size,
        preferred,
        keepalive_interval: keepalive,
        keepalive_max: 2,
        nodelay: true,
        ..Default::default()
    };

    let key = load_secret_key(&ssh.identity_file, None).context("loading identity file")?;
    let mut session = client::connect(Arc::new(config), (ssh.host.as_str(), ssh.port), AcceptAnyHostKey).await?;
    let hash = session.best_supported_rsa_hash().await?.flatten();
    let auth = session
        .authenticate_publickey(&ssh.login_name, PrivateKeyWithHashAlg::new(Arc::new(key), hash))
        .await?;
    if !auth.success() {
        bail!("public key authentication failed");
    }
    Ok(session)
}

async fn sftp_stream(
    session: &client::Handle<AcceptAnyHostKey>,
) -> Result<russh::ChannelStream<client::Msg>> {
    let channel = session.channel_open_session().await?;
    channel.request_subsystem(true, "sftp").await?;
    Ok(channel.into_stream())
}

async fn raw_sftp(ssh: &SshArgs, session: &client::Handle<AcceptAnyHostKey>) -> Result<RawSftpSession> {
    let mut raw = RawSftpSession::new_with_config(sftp_stream(session).await?, sftp_config(ssh));
    raw.init().await?;
    if let Ok(limits) = raw.limits().await {
        raw.set_limits(limits.into());
    }
    Ok(raw)
}

// MARK: - Info

async fn info(ssh: &SshArgs) -> Result<()> {
    let session = connect(ssh, None).await?;
    let raw = RawSftpSession::new_with_config(sftp_stream(&session).await?, sftp_config(ssh));
    let version = raw.init().await?;
    println!("SFTP version {}", version.version);
    let mut extensions: Vec<_> = version.extensions.iter().collect();
    extensions.sort();
    for (name, data) in extensions {
        println!("  extension {name} = {data}");
    }
    let limits = raw.limits().await?;
    println!(
        "limits: packet={} read={} write={} handles={}",
        limits.max_packet_len, limits.max_read_len, limits.max_write_len, limits.max_open_handles
    );
    Ok(())
}

// MARK: - Large transfers

async fn upload(ssh: &SshArgs, src: &PathBuf, dst: &str, api: TransferApi) -> Result<()> {
    let session = connect(ssh, None).await?;
    let size = std::fs::metadata(src)?.len();
    let start = Instant::now();
    match api {
        TransferApi::Raw => upload_raw(&raw_sftp(ssh, &session).await?, src, dst, ssh).await?,
        TransferApi::File => {
            let sftp = SftpSession::new_with_config(sftp_stream(&session).await?, sftp_config(ssh)).await?;
            upload_file(&sftp, src, dst, ssh.chunk_size as usize).await?
        }
    }
    report("upload", size, start.elapsed());
    Ok(())
}

async fn download(ssh: &SshArgs, src: &str, dst: &PathBuf, api: TransferApi) -> Result<()> {
    let session = connect(ssh, None).await?;
    let start = Instant::now();
    let size = match api {
        TransferApi::Raw => download_raw(&raw_sftp(ssh, &session).await?, src, dst, ssh).await?,
        TransferApi::File => {
            let sftp = SftpSession::new_with_config(sftp_stream(&session).await?, sftp_config(ssh)).await?;
            download_file(&sftp, src, dst, ssh.chunk_size as usize).await?
        }
    };
    report("download", size, start.elapsed());
    Ok(())
}

async fn upload_raw(raw: &RawSftpSession, src: &PathBuf, dst: &str, ssh: &SshArgs) -> Result<()> {
    let flags = OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE;
    let handle = raw.open(dst, flags, FileAttributes::empty()).await?.handle;
    let local = StdFile::open(src)?;
    let size = local.metadata()?.len();
    let chunk = ssh.chunk_size as u64;

    let mut offset = 0u64;
    let mut pending = FuturesOrdered::new();
    while offset < size || !pending.is_empty() {
        while offset < size && pending.len() < ssh.in_flight {
            let len = chunk.min(size - offset) as usize;
            let mut buf = vec![0u8; len];
            local.read_exact_at(&mut buf, offset)?;
            pending.push_back(raw.write(handle.as_str(), offset, buf));
            offset += len as u64;
        }
        if let Some(result) = pending.next().await {
            result?;
        }
    }
    drop(pending);
    raw.close(handle).await?;
    Ok(())
}

async fn download_raw(raw: &RawSftpSession, src: &str, dst: &PathBuf, ssh: &SshArgs) -> Result<u64> {
    let handle = raw.open(src, OpenFlags::READ, FileAttributes::empty()).await?.handle;
    let size = raw.fstat(handle.as_str()).await?.attrs.size.context("server omitted size")?;
    let local = StdFile::create(dst)?;
    let chunk = ssh.chunk_size as u64;

    let mut next_offset = 0u64;
    let mut retries: Vec<(u64, u64)> = Vec::new();
    let mut pending = FuturesUnordered::new();
    loop {
        while pending.len() < ssh.in_flight {
            let (offset, len) = if let Some(retry) = retries.pop() {
                retry
            } else if next_offset < size {
                let len = chunk.min(size - next_offset);
                next_offset += len;
                (next_offset - len, len)
            } else {
                break;
            };
            let read = raw.read(handle.as_str(), offset, len as u32);
            pending.push(async move { (offset, len, read.await) });
        }
        let Some((offset, len, result)) = pending.next().await else { break };
        let data = result?.data;
        local.write_all_at(&data, offset)?;
        if (data.len() as u64) < len {
            retries.push((offset + data.len() as u64, len - data.len() as u64));
        }
    }
    drop(pending);
    raw.close(handle).await?;
    Ok(size)
}

async fn upload_file(sftp: &SftpSession, src: &PathBuf, dst: &str, chunk: usize) -> Result<()> {
    let flags = OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE;
    let mut remote = sftp.open_with_flags(dst, flags).await?;
    let mut local = tokio::fs::File::open(src).await?;
    let mut buf = vec![0u8; chunk];
    loop {
        let n = local.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        remote.write_all(&buf[..n]).await?;
    }
    remote.shutdown().await?;
    Ok(())
}

async fn download_file(sftp: &SftpSession, src: &str, dst: &PathBuf, chunk: usize) -> Result<u64> {
    let mut remote = sftp.open(src).await?;
    let mut local = tokio::fs::File::create(dst).await?;
    let mut buf = vec![0u8; chunk];
    let mut total = 0u64;
    loop {
        let n = remote.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        local.write_all(&buf[..n]).await?;
        total += n as u64;
    }
    local.flush().await?;
    Ok(total)
}

fn report(label: &str, bytes: u64, elapsed: Duration) {
    let mib = bytes as f64 / (1024.0 * 1024.0);
    println!(
        "{label}: {mib:.0} MiB in {:.2}s = {:.1} MiB/s",
        elapsed.as_secs_f64(),
        mib / elapsed.as_secs_f64()
    );
}

// MARK: - Small files

async fn small_files(ssh: &SshArgs, dir: &str, count: usize, size: usize, concurrency: usize) -> Result<()> {
    let session = connect(ssh, None).await?;
    let raw = raw_sftp(ssh, &session).await?;
    let _ = raw.mkdir(dir, FileAttributes::empty()).await;
    let payload: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
    let paths: Vec<String> = (0..count).map(|i| format!("{dir}/f{i:05}")).collect();
    let raw = &raw;

    let phase = |label: &'static str, start: Instant| {
        let elapsed = start.elapsed();
        println!(
            "small-files {label:<7} {count} ops in {:.3}s = {:.0} ops/s",
            elapsed.as_secs_f64(),
            count as f64 / elapsed.as_secs_f64()
        );
    };

    let start = Instant::now();
    for_each(&paths, concurrency, |path| {
        let payload = payload.clone();
        async move {
            let flags = OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE;
            let handle = raw.open(path, flags, FileAttributes::empty()).await?.handle;
            raw.write(handle.as_str(), 0, payload).await?;
            raw.close(handle).await?;
            Ok(())
        }
    })
    .await?;
    phase("write", start);

    let start = Instant::now();
    let handle = raw.opendir(dir).await?.handle;
    let mut entries = 0;
    loop {
        match raw.readdir(handle.as_str()).await {
            Ok(name) => entries += name.files.len(),
            Err(russh_sftp::client::error::Error::Status(s)) if s.status_code == StatusCode::Eof => break,
            Err(e) => return Err(e.into()),
        }
    }
    raw.close(handle).await?;
    let elapsed = start.elapsed();
    println!("small-files list    {entries} entries in {:.3}s", elapsed.as_secs_f64());

    let start = Instant::now();
    for_each(&paths, concurrency, |path| async move {
        raw.stat(path).await?;
        Ok(())
    })
    .await?;
    phase("stat", start);

    let start = Instant::now();
    for_each(&paths, concurrency, |path| async move {
        let handle = raw.open(path, OpenFlags::READ, FileAttributes::empty()).await?.handle;
        let data = raw.read(handle.as_str(), 0, size as u32).await?;
        raw.close(handle).await?;
        if data.data.len() != size {
            bail!("short read on {path}");
        }
        Ok(())
    })
    .await?;
    phase("read", start);

    let start = Instant::now();
    for_each(&paths, concurrency, |path| async move {
        raw.remove(path).await?;
        Ok(())
    })
    .await?;
    phase("delete", start);

    raw.rmdir(dir).await?;
    Ok(())
}

async fn for_each<'a, F, Fut>(paths: &'a [String], concurrency: usize, op: F) -> Result<()>
where
    F: Fn(&'a str) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    let mut pending = FuturesUnordered::new();
    let mut iter = paths.iter();
    loop {
        while pending.len() < concurrency {
            let Some(path) = iter.next() else { break };
            pending.push(op(path));
        }
        match pending.next().await {
            Some(result) => result?,
            None => return Ok(()),
        }
    }
}

// MARK: - Stalled server

async fn stall(
    ssh: &SshArgs,
    ready_file: &PathBuf,
    go_file: &PathBuf,
    keepalive_secs: Option<u64>,
    request_timeout_secs: u64,
) -> Result<()> {
    let session = connect(ssh, keepalive_secs.map(Duration::from_secs)).await?;
    let raw = raw_sftp(ssh, &session).await?;
    raw.set_timeout(request_timeout_secs);
    raw.stat("/").await?;
    std::fs::write(ready_file, b"")?;
    while !go_file.exists() {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let start = Instant::now();
    let result = tokio::time::timeout(Duration::from_secs(180), raw.stat("/")).await;
    let elapsed = start.elapsed().as_secs_f64();
    match result {
        Ok(Ok(_)) => println!("stall: stat unexpectedly succeeded after {elapsed:.1}s"),
        Ok(Err(e)) => println!("stall: stat failed after {elapsed:.1}s: {e}"),
        Err(_) => println!("stall: still hung after {elapsed:.1}s (gave up)"),
    }
    println!("stall: session closed = {}", session.is_closed());
    Ok(())
}
