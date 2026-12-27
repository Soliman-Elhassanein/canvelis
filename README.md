<p align="center">
  <img src="brand/logo-animated.svg" width="120" alt="">
</p>

<h1 align="center"><img src="brand/wordmark.svg" height="56" alt="Canvelis"></h1>

<p align="center"><em><strong>Write past the edge.</strong></em><br>
Every page has room around it, and every canvas goes deeper.</p>

Canvelis is a free, open-source app for handwriting and drawing. Write on pages, or on a canvas with
no edges that you can zoom into forever.

[Download](https://github.com/Soliman-Elhassanein/canvelis/releases/latest) ·
[Report a problem](https://github.com/Soliman-Elhassanein/canvelis/issues) ·
[Contribute](CONTRIBUTING.md)

> **Early preview.** Canvelis is still in early development. Keep a copy of any notes you can't afford
> to lose.

## Your files

You choose the folder your canvases live in. Each canvas is one `.cnvl` file there, so you can copy it,
back it up or move it to another device like any other file. You don't need an account.

## Download

Get the latest version from [Releases](https://github.com/Soliman-Elhassanein/canvelis/releases/latest).

| Device | File |
|---|---|
| Windows 10 and 11 | `canvelis-…-windows-x64-setup.exe` (installer) or `.zip` |
| Linux (Ubuntu, Debian) | `canvelis-…-linux-amd64.deb` |
| Linux (others) | `Canvelis-x86_64.AppImage` or `canvelis-…-linux-x64.tar.gz` |
| Android | `canvelis-…-android.apk` |

macOS, iPhone, iPad and a web version are planned.

**Windows** may warn that the installer is from an unknown publisher, because it is not code-signed
yet. Choose **More info**, then **Run anyway**.

**Android** asks you to allow installs from your browser or file manager the first time.

## Updates

The Windows installer version and the Linux AppImage update when Canvelis closes. So does an unpacked
Linux tarball, if Canvelis can write to its folder. To choose when to update, turn off **Install updates
automatically** in **Settings → About**.

With the `.deb`, the Windows `.zip` or the Android app, download the new version from Releases and
install it yourself.

## Build it yourself

Canvelis is written in Flutter and Rust. [`mise.toml`](mise.toml) lists the versions it is built with.

```sh
git clone https://github.com/Soliman-Elhassanein/canvelis.git
cd canvelis/app
flutter run
```

On Linux, install `clang`, `cmake`, `ninja-build`, `pkg-config` and `libgtk-3-dev` first. To send a
change, read [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Canvelis is free and open source under the [MIT license](LICENSE).
