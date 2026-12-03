use std::env;
use std::fs::{File, OpenOptions};
use std::io::{self, Seek, Write};
use std::path::Path;

use fatfs::{FatType, FileSystem, FormatVolumeOptions, FsOptions, StdIoWrapper};

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn copy_into<T: Write>(path: &Path, mut destination: T) -> io::Result<()> {
    let mut source = File::open(path)?;
    if !source.metadata()?.is_file() {
        return Err(invalid("boot artifact is not a regular file"));
    }
    io::copy(&mut source, &mut destination)?;
    destination.flush()
}

fn write_esp(output: &Path, size_mib: u64, boot: [&Path; 3]) -> io::Result<()> {
    let size = size_mib.checked_mul(1 << 20).ok_or_else(|| invalid("ESP size overflow"))?;
    let mut image = OpenOptions::new().read(true).write(true).create_new(true).open(output)?;
    image.set_len(size)?;
    fatfs::format_volume(
        &mut StdIoWrapper::new(&mut image),
        FormatVolumeOptions::new().fat_type(FatType::Fat32).volume_label(*b"EFI        "),
    )?;
    image.rewind()?;
    let volume = FileSystem::new(StdIoWrapper::new(&mut image), FsOptions::new())?;
    {
        let root = volume.root_dir();
        let directory = root.create_dir("EFI")?.create_dir("BOOT")?;
        for (path, name) in boot.into_iter().zip(["BOOTX64.EFI", "kernel", "initfs"]) {
            copy_into(path, directory.create_file(name)?)?;
        }
        let mut startup = root.create_file("startup.nsh")?;
        startup.write_all(b"\\EFI\\BOOT\\BOOTX64.EFI\r\n")?;
        startup.flush()?;
    }
    volume.stats()?;
    volume.unmount()?;
    image.sync_all()
}

fn main() -> io::Result<()> {
    let mut args = env::args_os().skip(1);
    let [Some(output), Some(size), Some(loader), Some(kernel), Some(initfs), None] =
        std::array::from_fn(|_| args.next())
    else {
        return Err(invalid("usage: redox-esp-writer NEW_IMAGE SIZE_MIB BOOTX64.EFI KERNEL INITFS"));
    };
    let size = size.to_str().and_then(|value| value.parse().ok()).ok_or_else(|| invalid("invalid ESP size"))?;
    write_esp(Path::new(&output), size, [&loader, &kernel, &initfs].map(Path::new))
}
