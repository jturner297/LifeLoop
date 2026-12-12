 <p align="center">
  <img src="_resources/Images/LifeLoopLogo.png" alt="thumbnail" width="400">
</p>

---

Life Loop is a discreet, wearable device that continuously monitors a loved one’s
location and vitals, instantly alerting a shared family network and EMS if a health
crisis or fall occurs.

---

## Repository Structure

| Directory | Description |
| :--- | :--- |
| [`Software/LifeLoop-iOS/`](Software/LifeLoop-iOS/) | SwiftUI iOS companion app for Wearer and Caregiver/Family modes ([iOS App Documentation](Software/LifeLoop-iOS/README.md)) |
| [`EdgeAI/EdgeImpulse/`](EdgeAI/EdgeImpulse/) | nRF52840 fall-detection firmware (`UpdatedNrfCode.ino`), Edge Impulse ML library (`1.0.2`), and fall dataset |
| [`Firmware/`](Firmware/) | Standalone sensor and BLE firmware prototypes (accelerometer, GPS, heart rate, BLE) |
| [`_resources/`](_resources/) | Project documentation PDFs (Concept Proposal, PRD) and branding assets |

