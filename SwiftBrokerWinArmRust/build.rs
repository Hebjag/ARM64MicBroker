fn main() {
    println!("cargo:rerun-if-changed=app.ico");

    #[cfg(windows)]
    {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("app.ico");
        res.set("ProductName", "Swift ARM64 Mic Broker (Rust)");
        res.set(
            "FileDescription",
            "Native Rust Windows ARM64 Mic Broker (http://127.0.0.1:5000)",
        );
        res.compile().expect("failed to embed Windows icon resource");
    }
}
