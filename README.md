<p align="center">
  <img src="resources/branding/LifeLoopLogo.png" alt="Life Loop Logo" width="320" />
</p>

# Life Loop

**Life Loop** is a discreet, wearable device that continuously monitors a loved one’s location and vitals, instantly alerting a shared family network and EMS if a health crisis or fall occurs.


---
## Project Walkthrough & Demo

<p align="center">
  <a href="https://www.youtube.com/watch?v=NmShF07KpkQ">
    <img src="https://img.youtube.com/vi/NmShF07KpkQ/maxresdefault.jpg" alt="Watch the Life Loop Project Walkthrough and Live Demo on YouTube" width="680" />
  </a>
</p>

<p align="center">
  <em>Click above to watch the full presentation (13:37)</em><br />
</p>

---
## System Overview

| Subsystem | Stack / Core Components | Location |
| :--- | :--- | :--- |
| **Hardware (PCB)** | Custom 2-layer KiCad PCB (`LLV2`, 30.5 mm x 23.5 mm), Seeed Studio XIAO nRF52840 Sense, MAX30102 sensor, coin vibration motor + MOSFET driver, physical cancel switch, 3.7 V 200 mAh LiPo | [`pcb/`](pcb/) |
| **Firmware** | Consolidated Arduino/nRF52840 BLE + sensor + fall-detection sketch | [`firmware/nrf/`](firmware/nrf/) |
| **Edge AI** | Fall-detection training dataset (Edge Impulse model deployed on nRF52840) | [`edge-ai/`](edge-ai/) |
| **Cloud Backend** | AWS Lambda (Node.js ESM `.mjs` handlers) + database/API schema | [`backend/`](backend/) |
| **iOS Companion App** | Swift / SwiftUI, CoreBluetooth (`BLEMonitor`), CoreLocation, EMS countdown alarm, family monitoring | [`ios/LifeLoop-iOS/`](ios/LifeLoop-iOS/) |
| **Documentation & Branding** | Final project report, PRD, concept proposals, and visual assets | [`resources/`](resources/) |

---

## Repository Structure

```text
LifeLoop/
├── backend/
│   ├── lambdas/
│   │   ├── account-phone-manager/   # Account & phone number record management
│   │   ├── check-in/                # Routine user check-in handler
│   │   ├── device-manager/          # Wearable device registration & state
│   │   ├── emergency-call/          # Emergency call escalation trigger
│   │   ├── emergency-manager/       # Active SOS event lifecycle & alerts
│   │   └── family-manager/          # Caregiver & family group management
│   └── schema/
│       └── schema.json              # Backend data & API schema
├── edge-ai/
│   └── datasets/
│       └── fall_dataset.csv         # Labeled IMU dataset for fall classification
├── firmware/
│   └── nrf/
│       └── lifeloop_nrf.ino         # Production XIAO nRF52840 Sense firmware
├── ios/
│   └── LifeLoop-iOS/                # Native SwiftUI iOS companion app
├── pcb/
│   ├── LLV1/                        # V1 prototype KiCad project & 3D STEP
│   ├── LLV2/                        # V2 production KiCad project, renders, BOM & CPL
│   ├── Gerbers/                     # V1 Gerber fabrication files
│   └── Materials/                   # Custom symbols, footprints, and 3D STEP models
└── resources/
    ├── documentation/               # Final Project Report, PRD, and Concept Proposals
    └── branding/                    # Logos and presentation graphics
```

---

## Getting Started by Subsystem

### 1. Hardware (`pcb/`)

<p align="center">
  <img src="pcb/LLV2/pcb_front.png" alt="Life Loop V2 PCB Front Render" width="280" />
  <img src="pcb/LLV2/pcb_back.png" alt="Life Loop V2 PCB Back Render" width="280" />
</p>

* **Active Design:** Open `pcb/LLV2/LLV2.kicad_pro` in **KiCad** for the V2 production board (30.5 mm x 23.5 mm footprint, integrated coin vibration motor driver, castellated MAX30102 mounting, and direct LiPo battery through-holes).
* **Manufacturing Outputs:** Ready-to-order BOM (`bom.csv`), pick-and-place (`positions.csv`), IPC netlist, and Gerber bundle live under `pcb/LLV2/production/`.
* **Legacy Revision:** The initial prototype board (`LLV1`) and its Gerbers are preserved in `pcb/LLV1/` and `pcb/Gerbers/`.

### 2. Firmware (`firmware/nrf/`)
* Open `firmware/nrf/lifeloop_nrf.ino` in the Arduino IDE with the **Seeed nRF52 Boards** package installed for the **Seeed Studio XIAO nRF52840 Sense**.
* Install the required MAX30102, IMU, BLE, and Edge Impulse fall-detection (`1.0.2`) Arduino libraries before compiling and flashing.

### 3. Cloud Backend (`backend/`)
* Each directory inside `backend/lambdas/` contains an independent Node.js ES module (`.mjs`) AWS Lambda handler corresponding to its deployed function.
* Reference `backend/schema/schema.json` when updating API payloads or backend schema definitions.

### 4. iOS Companion App (`ios/LifeLoop-iOS/`)
1. Navigate to `ios/LifeLoop-iOS/Secrets/`, duplicate `Secrets.xcconfig.example` as `Secrets.xcconfig`, and fill in your local AWS/API values (`Secrets.xcconfig` is gitignored).
2. Open `ios/LifeLoop-iOS/LifeLoop.xcodeproj` in Xcode, let Swift Package Manager resolve dependencies, and build to a physical iOS device (CoreBluetooth BLE scanning is not supported in the iOS Simulator).
3. See [`ios/LifeLoop-iOS/README.md`](ios/LifeLoop-iOS/README.md) for full iOS architecture and setup documentation.

---

## Documentation

Project deliverables and design history are located in [`resources/documentation/`](resources/documentation/):
* **Final Project Report:** `TeamSC_FinalProjectReport.pdf`
* **Product Requirements Document:** `TeamSC_PRD(Revision).pdf`
* **Concept Proposals:** `TeamSC_ConceptProposal.pdf` and `TeamSC_ConceptProposalDocument.pdf`
