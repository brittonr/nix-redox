// Assemble two *prepared* regular partition images without opening a device.
// The seed has no guest-native GPT utility. FAT and RedoxFS formatting are
// deliberately outside this writer; it only creates the GPT envelope.
use std::env;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

const SECTOR: u64 = 512;
const ALIGN: u64 = 2048; // 1 MiB partition starts
const ENTRY_COUNT: usize = 128;
const ENTRY_SIZE: usize = 128;
const ENTRY_BYTES: usize = ENTRY_COUNT * ENTRY_SIZE;
const ENTRY_SECTORS: u64 = ENTRY_BYTES as u64 / SECTOR;
const ESP_TYPE: [u8; 16] = [
    0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e,
    0xc9, 0x3b,
];
// Same ordinary Linux-filesystem GPT type selected by the host parted recipe.
const ROOT_TYPE: [u8; 16] = [
    0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47,
    0x7d, 0xe4,
];

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn align_up(value: u64, alignment: u64) -> io::Result<u64> {
    value
        .checked_add(alignment - 1)
        .map(|n| n / alignment * alignment)
        .ok_or_else(|| invalid("disk size overflow"))
}

fn image(path: &Path) -> io::Result<(File, u64)> {
    // The caller passes *partition outputs* in the immutable store, never a
    // running VM's disk image, a device node or a symlink to one.
    if !path.starts_with("/nix/store/") {
        return Err(invalid("partition input must be a /nix/store output"));
    }
    let metadata = std::fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() % SECTOR != 0 {
        return Err(invalid("partition input must be a nonempty, sector-aligned regular file"));
    }
    let mut file = File::open(path)?;
    if metadata.len() >= 2 * SECTOR {
        let mut signature = [0_u8; 8];
        file.seek(SeekFrom::Start(SECTOR))?;
        file.read_exact(&mut signature)?;
        if &signature == b"EFI PART" {
            return Err(invalid("input is a GPT disk, not a partition image"));
        }
        file.seek(SeekFrom::Start(0))?;
    }
    Ok((file, metadata.len() / SECTOR))
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = !0_u32;
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xedb8_8320_u32 & (0_u32.wrapping_sub(crc & 1)));
        }
    }
    !crc
}

fn put_u32(bytes: &mut [u8], at: usize, value: u32) {
    bytes[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

fn put_u64(bytes: &mut [u8], at: usize, value: u64) {
    bytes[at..at + 8].copy_from_slice(&value.to_le_bytes());
}

// Stable, content-addressed *path* identities, not a cryptographic digest.
// Prepared partition store paths differ for distinct native closures.
fn guid(tag: u8, esp: &Path, root: &Path) -> [u8; 16] {
    const OFFSET: u128 = 0x6c62_272e_07bb_0142_62b8_2175_6295_c58d;
    const PRIME: u128 = 0x0000_0000_0100_0000_0000_0000_0000_013b;
    let mut hash = OFFSET;
    for byte in [tag].into_iter().chain(esp.to_string_lossy().bytes()).chain([0])
        .chain(root.to_string_lossy().bytes())
    {
        hash = (hash ^ u128::from(byte)).wrapping_mul(PRIME);
    }
    let mut bytes = hash.to_le_bytes();
    bytes[7] = (bytes[7] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    bytes
}

fn entry(bytes: &mut [u8], index: usize, kind: [u8; 16], id: [u8; 16], start: u64, end: u64, name: &str) {
    let at = index * ENTRY_SIZE;
    bytes[at..at + 16].copy_from_slice(&kind);
    bytes[at + 16..at + 32].copy_from_slice(&id);
    put_u64(bytes, at + 32, start);
    put_u64(bytes, at + 40, end);
    for (i, unit) in name.encode_utf16().enumerate() {
        bytes[at + 56 + i * 2..at + 58 + i * 2].copy_from_slice(&unit.to_le_bytes());
    }
}

fn header(current: u64, other: u64, entries_lba: u64, last: u64, disk_id: [u8; 16], entries_crc: u32) -> [u8; 512] {
    let mut bytes = [0_u8; 512];
    bytes[..8].copy_from_slice(b"EFI PART");
    put_u32(&mut bytes, 8, 0x0001_0000);
    put_u32(&mut bytes, 12, 92);
    put_u64(&mut bytes, 24, current);
    put_u64(&mut bytes, 32, other);
    put_u64(&mut bytes, 40, 34);
    put_u64(&mut bytes, 48, last - ENTRY_SECTORS - 1);
    bytes[56..72].copy_from_slice(&disk_id);
    put_u64(&mut bytes, 72, entries_lba);
    put_u32(&mut bytes, 80, ENTRY_COUNT as u32);
    put_u32(&mut bytes, 84, ENTRY_SIZE as u32);
    put_u32(&mut bytes, 88, entries_crc);
    let crc = crc32(&bytes[..92]);
    put_u32(&mut bytes, 16, crc);
    bytes
}

fn write_at(output: &mut File, sector: u64, data: &[u8]) -> io::Result<()> {
    output.seek(SeekFrom::Start(sector * SECTOR))?;
    output.write_all(data)
}

fn copy_at(output: &mut File, sector: u64, input: &mut File, sectors: u64) -> io::Result<()> {
    output.seek(SeekFrom::Start(sector * SECTOR))?;
    let copied = io::copy(input, output)?;
    if copied != sectors * SECTOR {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "partition changed while copying"));
    }
    Ok(())
}

fn assemble(esp_path: &Path, root_path: &Path, output_path: &Path) -> io::Result<()> {
    let (mut esp, esp_sectors) = image(esp_path)?;
    let (mut root, root_sectors) = image(root_path)?;
    let esp_start = ALIGN;
    let root_start = align_up(esp_start.checked_add(esp_sectors).ok_or_else(|| invalid("ESP size overflow"))?, ALIGN)?;
    let root_end = root_start.checked_add(root_sectors - 1).ok_or_else(|| invalid("root size overflow"))?;
    let total = align_up(root_end.checked_add(1 + ENTRY_SECTORS + 1).ok_or_else(|| invalid("disk size overflow"))?, ALIGN)?;
    let last = total - 1;
    if root_end > last - ENTRY_SECTORS - 1 {
        return Err(invalid("root overlaps backup GPT"));
    }

    let mut entries = [0_u8; ENTRY_BYTES];
    entry(&mut entries, 0, ESP_TYPE, guid(1, esp_path, root_path), esp_start, esp_start + esp_sectors - 1, "ESP");
    entry(&mut entries, 1, ROOT_TYPE, guid(2, esp_path, root_path), root_start, root_end, "RedoxFS");
    let entries_crc = crc32(&entries);
    let disk_id = guid(0, esp_path, root_path);

    // create_new refuses existing output paths (including symlinks and devices).
    let mut output = OpenOptions::new().write(true).create_new(true).open(output_path)?;
    if !output.metadata()?.is_file() {
        return Err(invalid("output must be a new regular file"));
    }
    output.set_len(total.checked_mul(SECTOR).ok_or_else(|| invalid("disk size overflow"))?)?;

    let mut mbr = [0_u8; 512];
    mbr[446 + 4] = 0xee; // Protective MBR: cover the disk (saturate above 2 TiB).
    put_u32(&mut mbr, 446 + 8, 1);
    put_u32(&mut mbr, 446 + 12, u32::try_from(last).unwrap_or(u32::MAX));
    mbr[510..512].copy_from_slice(&[0x55, 0xaa]);
    write_at(&mut output, 0, &mbr)?;
    write_at(&mut output, 1, &header(1, last, 2, last, disk_id, entries_crc))?;
    write_at(&mut output, 2, &entries)?;
    copy_at(&mut output, esp_start, &mut esp, esp_sectors)?;
    copy_at(&mut output, root_start, &mut root, root_sectors)?;
    write_at(&mut output, last - ENTRY_SECTORS, &entries)?;
    write_at(&mut output, last, &header(last, 1, last - ENTRY_SECTORS, last, disk_id, entries_crc))?;
    output.sync_all()?;
    Ok(())
}

fn main() -> io::Result<()> {
    let mut args = env::args_os();
    let _program = args.next();
    let esp = args.next().ok_or_else(|| invalid("usage: assemble-install-media ESP ROOT NEW_OUTPUT"))?;
    let root = args.next().ok_or_else(|| invalid("missing root image"))?;
    let output = args.next().ok_or_else(|| invalid("missing output path"))?;
    if args.next().is_some() {
        return Err(invalid("unexpected argument"));
    }
    assemble(Path::new(&esp), Path::new(&root), Path::new(&output))
}
