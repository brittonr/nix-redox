//! `snix-protos OUT INCLUDE FILE...` writes the FileDescriptorSet that
//! `protoc --include_imports --include_source_info -I INCLUDE -o OUT FILE...`
//! writes. Redox has no protoc; protox is a pure-Rust protobuf compiler that
//! also supplies the google/protobuf well-known types.
use prost::Message;
use std::{env, fs, process::ExitCode};

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let [out, include, files @ ..] = args.as_slice() else {
        eprintln!("usage: snix-protos OUT INCLUDE FILE...");
        return ExitCode::from(2);
    };
    if files.is_empty() {
        eprintln!("usage: snix-protos OUT INCLUDE FILE...");
        return ExitCode::from(2);
    }
    let mut compiler = match protox::Compiler::new([include]) {
        Ok(compiler) => compiler,
        Err(error) => {
            eprintln!("snix-protos: {error}");
            return ExitCode::FAILURE;
        }
    };
    compiler.include_imports(true).include_source_info(true);
    if let Err(error) = compiler.open_files(files) {
        eprintln!("snix-protos: {error:?}");
        return ExitCode::FAILURE;
    }
    if let Err(error) = fs::write(out, compiler.file_descriptor_set().encode_to_vec()) {
        eprintln!("snix-protos: writing {out}: {error}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
