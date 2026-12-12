# HP OMEN Key Remapper & Bloatware Suppressor

A lightweight, background utility written in PowerShell and VBScript to intercept the physical OMEN key on HP OMEN laptops. It suppresses default background services and redirects the key to custom shortcuts (**1x, 2x, 3x taps** and **`Ctrl + OMEN`**) with a built-in configuration UI (**OMEN Key Center**).

## Motivation

HP OMEN laptops feature a dedicated hardware key mapped to launch OMEN Gaming Hub. This software suite initiates background services (`OmenCommandCenterBackground.exe`) that continuously consume system RAM and CPU overhead.

This project provides a dependency-free solution to disable the heavy background process and repurpose the physical key into a multi-action shortcut using native Windows components.

## Features

- **Real-Time Multi-Tap & Modifier Support**:
  - **1x, 2x, 3x taps** with an adjustable tap-delay window (`250 ms` – `900 ms`).
  - **`Ctrl + OMEN`** instant modifier shortcut (defaults to opening **OMEN Key Center**).
- **OMEN Key Center (WPF UI)**:
  - **Dark / Light** theme toggle.
  - **English / Spanish** (`EN` / `ES`) language toggle.
  - Built-in **App Picker** with Start Menu search and application icons (plus classic file browser fallback).
  - One-click **Start with Windows** toggle.
  - Resizable, borderless, responsive layout.

## Technical Overview

The application relies on Windows Management Instrumentation (WMI) to capture driver-level keyboard events directly from the HP system driver interface (`hpqBEvnt`).

- **Process Management**: Optionally terminates active instances of `OmenCommandCenterBackground.exe` on startup.
- **Hardware Interception**: Uses a real-time C# `ManagementEventWatcher` listening to `root\wmi` events filtered by `EventID = 29` and `EventData = 8613`, paired with `GetAsyncKeyState` to detect `Ctrl + OMEN` with zero polling delay.
- **Silent Launcher**: `OmenKeyManager.vbs` launches `OmenKeyManager.ps1` hidden (`-WindowStyle Hidden -STA`) via `wscript.exe` with no console flash.
- **Zero External Dependencies**: Uses built-in Windows PowerShell 5.1, .NET WPF, and Windows Script Host.

## Usage & Customization

1. Run `OmenKeyManager.vbs` (or `powershell.exe -ExecutionPolicy Bypass -STA -File OmenKeyManager.ps1`).
2. Press **`Ctrl + OMEN`** at any time to open **OMEN Key Center**.
3. Assign your preferred applications or actions to **Single Tap**, **Double Tap**, **Triple Tap**, and **Hold Ctrl + OMEN**, then click **Save Settings** (stored in `config.json`).

## Screenshots

<img width="723" height="701" alt="Captura de pantalla 2026-12-12 092137" src="https://github.com/user-attachments/assets/c65a3d6c-e5e6-466e-a5e2-09c8ef287c74" />


## Technical Background & Reverse Engineering

Unlike standard key remapping software that listens to generic virtual key codes, the physical OMEN key sends low-level hardware signals handled directly by HP's proprietary system drivers (`WH_KEYBOARD_LL` receives no key events).

Through reverse engineering WMI (Windows Management Instrumentation) hardware events, the specific driver signal emitted by the HP keyboard driver (`hpqBEvnt`) was identified:

- **Namespace**: `root\wmi`
- **EventID**: `29`
- **EventData**: `8613`

By targeting these exact parameters directly at the WMI event-sink level, this utility bypasses the default HP event loop, suppressing the launch of OMEN Gaming Hub and allowing instant command execution.
