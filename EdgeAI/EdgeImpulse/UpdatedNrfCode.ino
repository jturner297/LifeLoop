#include <LifeLoop-Fall-Detection_inferencing.h>
#include <ArduinoBLE.h>
#include <Wire.h>
#include <LSM6DS3.h>          
#include "MAX30105.h"
#include <math.h>

// ── Hardware Definitions ──────────────────────────────────────────────────────
#define BUTTON_PIN D3
#define MOTOR_PIN  D2         // MOSFET Gate for Vibration Motor

// ── BLE Definitions ───────────────────────────────────────────────────────────
#define SERVICE_UUID           "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_TX "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_RX "6E400002-B5A3-F393-E0A9-E50E24DCCA9E" 

BLEService lifeLoopService(SERVICE_UUID);
BLECharacteristic txCharacteristic(CHARACTERISTIC_UUID_TX, BLENotify | BLERead, 48);
BLECharacteristic rxCharacteristic(CHARACTERISTIC_UUID_RX, BLEWrite | BLEWriteWithoutResponse, 32); 

// ── Hardware Objects ──────────────────────────────────────────────────────────
LSM6DS3 myIMU(I2C_MODE, 0x6A); 
MAX30105 particleSensor;

// ── LED State Tracking ────────────────────────────────────────────────────────
bool ledRedState = true; 

// ── Fall Detection Parameters & Edge Impulse Buffers ──────────────────────────
const float CONVERT_G_TO_MS2 = 9.81f;

const char* FALL_LABEL = "NewFall";        
const float FALL_PROB_THRESHOLD  = 0.85f;  // Edge AI confidence threshold
const float IMPACT_GATE_MS2      = 28.0f;  // Peak impact acceleration (m/s^2, ~2.85g)
const float SUSTAINED_IMPACT_MS2 = 20.0f;  // Multi-sample impact energy floor (~2.0g)
const float FREEFALL_GATE_MS2    = 7.5f;   // Pre-impact downward drop (< ~0.76g) within 600ms

const float MOTION_DEV_MS2       = 2.0f;   // Normal arm/walking motion (>2.0 m/s^2 off 1g)
const float MAX_ACTIVE_FRACTION  = 0.30f;  // >30% active samples during recovery auto-cancels
const unsigned long SETTLE_MS    = 1000;      
unsigned long recoverySamples = 0;
unsigned long activeSamples = 0;

const unsigned long OBSERVATION_WINDOW     = 4000; 
const unsigned long CANCEL_HOLD_TIME       = 2000; 
const unsigned long POWER_OFF_HOLD_TIME    = 10000; 

// Added Ping (5) and Sleeping (6) to the state machine
enum FallDetection { Normal = 0, Recovering = 3, Emergency = 4, Ping = 5, Sleeping = 6 };
FallDetection fallState = Normal;

unsigned long observationStartTime = 0;
unsigned long lastBlinkTime = 0;
unsigned long buttonPressStartTime = 0; 
bool buttonActionHandled = false;
bool returnToSleepAfterPing = false;
unsigned long lastMpuReadTime = 0;
// Automatically sync IMU polling interval to the Edge Impulse model's trained sample rate
const unsigned long MPU_READ_INTERVAL = (EI_CLASSIFIER_INTERVAL_MS >= 1)
    ? (unsigned long)(EI_CLASSIFIER_INTERVAL_MS + 0.5f)
    : 10UL;

float imuBuffer[EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE] = {0};
int imuBufferIndex = 0;

float magnitude(float x, float y, float z) {
  return sqrt(x*x + y*y + z*z);
}

// ── Battery Sensing ───────────────────────────────────────────────────────────
int getBatteryPercentage() {
#if defined(PIN_VBAT)
  #if defined(PIN_VBAT_ENABLE)
    pinMode(PIN_VBAT_ENABLE, OUTPUT);
    digitalWrite(PIN_VBAT_ENABLE, LOW); // LOW enables battery divider on XIAO nRF52840
    delayMicroseconds(200);
  #endif
  float raw = (float)analogRead(PIN_VBAT);
  #if defined(PIN_VBAT_ENABLE)
    digitalWrite(PIN_VBAT_ENABLE, HIGH); // Disable divider to save battery
  #endif
  float vbat = (raw * 3.3f / 1024.0f) * 1.515f;
  int pct = (int)((vbat - 3.2f) / (4.2f - 3.2f) * 100.0f);
  return constrain(pct, 0, 100);
#else
  return 100;
#endif
}

bool isDeviceCharging() {
#if defined(NRF_POWER)
  return (NRF_POWER->USBREGSTATUS & 1UL) != 0;
#else
  return false;
#endif
}

// ── Heart Rate Variables (DSP) ────────────────────────────────────────────────
unsigned long lastHrReadTime = 0;
// 10 ms (100 Hz) matches sampleRate=200 / sampleAverage=2 (100 Hz FIFO output)
const unsigned long HR_READ_INTERVAL = 10; 

bool wasOnWrist = false;
unsigned long onWristStartTime = 0;
unsigned long offWristStartTime = 0;
const long ON_WRIST_IR_THRESHOLD = 30000;
const unsigned long ON_WRIST_SETTLE_MS = 500;
const unsigned long OFF_WRIST_CLEAR_MS = 500;

#define MA_SIZE 8
long maBuffer[MA_SIZE] = {0};
int maIndex = 0;
long maSum = 0;
float dcPrev = 0;
float lastFiltered = 0;
unsigned long lastBeatTime = 0;
bool descending = false;
float troughValue = 0;

#define TROUGH_HISTORY 5
float troughHistory[TROUGH_HISTORY] = {0};
int troughHistIndex = 0;
int troughHistCount = 0;
float adaptiveThreshold = -8.0f;

#define BPM_BUFFER_SIZE 4
float bpmBuffer[BPM_BUFFER_SIZE] = {0};
int bpmIndex = 0;
int bpmCount = 0;
float currentBPM = 0;

long movingAverage(long newVal) {
  maSum -= maBuffer[maIndex];
  maBuffer[maIndex] = newVal;
  maSum += newVal;
  maIndex = (maIndex + 1) % MA_SIZE;
  return maSum / MA_SIZE;
}

float dcRemove(float raw) {
  // At 100 Hz, alpha=0.97 sets high-pass cutoff to ~0.48 Hz (29 BPM)
  dcPrev = 0.97f * dcPrev + 0.03f * raw;
  return raw - dcPrev;
}

void seedHRFilter(long initialIR) {
  maSum = 0;
  for (int i = 0; i < MA_SIZE; i++) {
    maBuffer[i] = initialIR;
    maSum += initialIR;
  }
  maIndex = 0;
  dcPrev = (float)initialIR;
  lastFiltered = 0;
  descending = false;
  troughValue = 0;
  troughHistIndex = 0;
  troughHistCount = 0;
  adaptiveThreshold = -8.0f;
  for (int i = 0; i < TROUGH_HISTORY; i++) troughHistory[i] = 0;
}

void updateThreshold(float newTroughDepth) {
  // Clamp extreme mechanical placement spikes so adaptiveThreshold never locks out steady pulses
  float clampedDepth = constrain(newTroughDepth, -100.0f, -4.0f);
  troughHistory[troughHistIndex] = clampedDepth;
  troughHistIndex = (troughHistIndex + 1) % TROUGH_HISTORY;
  if (troughHistCount < TROUGH_HISTORY) troughHistCount++;
  float sum = 0;
  for (int i = 0; i < troughHistCount; i++) sum += troughHistory[i];
  adaptiveThreshold = constrain((sum / troughHistCount) * 0.50f, -60.0f, -4.0f);
}

void addBPM(float newBPM) {
  if (bpmCount > 0 && fabs(newBPM - currentBPM) > 35.0f) {
    newBPM = 0.65f * currentBPM + 0.35f * newBPM;
  }
  bpmBuffer[bpmIndex] = newBPM;
  bpmIndex = (bpmIndex + 1) % BPM_BUFFER_SIZE;
  if (bpmCount < BPM_BUFFER_SIZE) bpmCount++;
  float sum = 0;
  for (int i = 0; i < bpmCount; i++) sum += bpmBuffer[i];
  currentBPM = sum / bpmCount;
}

void resetHR() {
  wasOnWrist = false;
  onWristStartTime = 0;
  lastBeatTime = 0;
  lastFiltered = 0; dcPrev = 0; descending = false; troughValue = 0;
  maIndex = 0; maSum = 0;
  for (int i = 0; i < MA_SIZE; i++) maBuffer[i] = 0;
  troughHistIndex = 0; troughHistCount = 0; adaptiveThreshold = -8.0f;
  bpmIndex = 0; bpmCount = 0; currentBPM = 0;
  for (int i = 0; i < TROUGH_HISTORY; i++) troughHistory[i] = 0;
  for (int i = 0; i < BPM_BUFFER_SIZE; i++) bpmBuffer[i] = 0;
}

void enterSleepMode() {
  fallState = Sleeping;
  buttonPressStartTime = 0;
  imuBufferIndex = 0;
  resetHR();
  particleSensor.shutDown();
  digitalWrite(MOTOR_PIN, LOW);
  digitalWrite(LED_RED, HIGH);
  digitalWrite(LED_GREEN, HIGH);
  digitalWrite(LED_BLUE, HIGH);
}

void wakeFromSleep() {
  particleSensor.wakeUp();
  resetHR();
  fallState = Normal;
  buttonPressStartTime = 0;
  imuBufferIndex = 0;
  ledRedState = true;
  digitalWrite(MOTOR_PIN, LOW);
  digitalWrite(LED_BLUE, LOW);
  digitalWrite(LED_RED, HIGH);
  digitalWrite(LED_GREEN, HIGH);
}

// ── Edge Filtering Variables ──────────────────────────────────────────────────
float lastSentBPM = -100.0;
FallDetection lastSentFallState = Normal;
bool lastSentCharging = false;
unsigned long lastKeepAliveTime = 0;
const unsigned long KEEP_ALIVE_INTERVAL = 3000;

// ── Setup ─────────────────────────────────────────────────────────────────────
void setup() {
  Serial.begin(115200);

  pinMode(LED_RED, OUTPUT);
  pinMode(LED_GREEN, OUTPUT);
  pinMode(LED_BLUE, OUTPUT);
  digitalWrite(LED_RED, HIGH);
  digitalWrite(LED_GREEN, HIGH);
  digitalWrite(LED_BLUE, HIGH);

  pinMode(BUTTON_PIN, INPUT_PULLUP);
  
  // Initialize Vibration Motor (Active-High via N-Channel MOSFET)
  pinMode(MOTOR_PIN, OUTPUT);
  digitalWrite(MOTOR_PIN, LOW); // Ensure motor starts OFF

  Wire.begin();
  
  myIMU.settings.accelRange = 8;
  // Match hardware ODR to Edge Impulse model frequency (LSM6DS3 supports 104 Hz / 208 Hz)
  myIMU.settings.accelSampleRate = (EI_CLASSIFIER_FREQUENCY >= 150) ? 208 : 104;
  myIMU.begin();

  if (particleSensor.begin(Wire, I2C_SPEED_FAST)) {
    // ledBrightness=60, sampleAverage=2, ledMode=2 (Red+IR), sampleRate=200 (100Hz averaged), pulseWidth=411, adcRange=8192
    particleSensor.setup(60, 2, 2, 200, 411, 8192);
  }
  
  if (!BLE.begin()) {
    while (1);
  }

  String mac = BLE.address(); 
  String idSuffix = mac.substring(12, 14) + mac.substring(15, 17);
  idSuffix.toUpperCase();
  String deviceName = "Life Loop " + idSuffix;

  BLE.setDeviceName(deviceName.c_str());
  BLE.setLocalName(deviceName.c_str());

  BLE.setAdvertisedService(lifeLoopService);
  lifeLoopService.addCharacteristic(txCharacteristic);
  lifeLoopService.addCharacteristic(rxCharacteristic);
  BLE.addService(lifeLoopService);

  txCharacteristic.writeValue("");
  BLE.advertise();

  Serial.println("---- Edge Impulse model info ----");
  Serial.print("Freq (Hz): ");  Serial.println(EI_CLASSIFIER_FREQUENCY);
  Serial.print("Axes: ");       Serial.println(EI_CLASSIFIER_RAW_SAMPLES_PER_FRAME);
  Serial.print("Frame size: "); Serial.println(EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE);
  Serial.println("Labels:");
  for (size_t i = 0; i < EI_CLASSIFIER_LABEL_COUNT; i++) {
    Serial.print("  ");
    Serial.println(ei_classifier_inferencing_categories[i]);
  }
  Serial.println("---------------------------------");
}

// ── Main Loop ─────────────────────────────────────────────────────────────────
void loop() {
  BLEDevice central = BLE.central();
  unsigned long now = millis();

  if (fallState != Sleeping && now - lastHrReadTime >= HR_READ_INTERVAL) {
    lastHrReadTime = now;
    particleSensor.check(); // Flush MAX30105 hardware FIFO into library buffer
    long irRaw = particleSensor.getIR();
    
    if (irRaw < ON_WRIST_IR_THRESHOLD) {
      if (offWristStartTime == 0) {
        offWristStartTime = now;
      } else if (now - offWristStartTime >= OFF_WRIST_CLEAR_MS) {
        resetHR();
      }
    } else {
      offWristStartTime = 0;
      if (!wasOnWrist) {
        wasOnWrist = true;
        onWristStartTime = now;
        seedHRFilter(irRaw);
      }

      long smoothed  = movingAverage(irRaw);
      float filtered = dcRemove((float)smoothed);

      // Re-center baseline quickly if finger pressure shifts sharply
      if (fabs(filtered) > 350.0f) {
        dcPrev = 0.80f * dcPrev + 0.20f * (float)smoothed;
        filtered = (float)smoothed - dcPrev;
        descending = false;
        troughValue = 0;
      }

      // Allow initial finger placement pressure to settle before detecting beats
      if (now - onWristStartTime >= ON_WRIST_SETTLE_MS) {
        // Decay adaptiveThreshold upward if no beats crossed recently so it can never get stuck
        if (lastBeatTime > 0 && (now - lastBeatTime) > 1200) {
          adaptiveThreshold *= 0.97f;
          if (adaptiveThreshold > -4.0f) adaptiveThreshold = -4.0f;
        }

        if (filtered < 0.0f) {
          if (filtered < lastFiltered) {
            descending = true;
          }
          if (filtered < troughValue) {
            troughValue = filtered;
          }
        }

        // Evaluate trough once the pulse wave rebounds past 40% of trough depth
        if (descending && filtered > lastFiltered && filtered > (troughValue * 0.4f)) {
          if (troughValue < adaptiveThreshold) {
            unsigned long delta = now - lastBeatTime;
            if (lastBeatTime > 0 && delta >= 330 && delta <= 1600) {
              addBPM(60000.0f / (float)delta);
              lastBeatTime = now;
              updateThreshold(troughValue);
            } else if (lastBeatTime == 0 || delta > 1600) {
              lastBeatTime = now;
              updateThreshold(troughValue);
            }
          }
          descending = false;
          troughValue = 0;
        }
      }
      lastFiltered = filtered;
    }
  }

  if (now - lastMpuReadTime >= MPU_READ_INTERVAL) {
    lastMpuReadTime = now;

    switch(fallState) {
      case Normal:
        digitalWrite(LED_BLUE, LOW);  
        digitalWrite(LED_RED, HIGH);
        digitalWrite(LED_GREEN, HIGH);
        digitalWrite(MOTOR_PIN, LOW);   // Turn off the vibration motor
        ledRedState = true;
        if (digitalRead(BUTTON_PIN) == LOW) {
          if (!buttonActionHandled) {
            if (buttonPressStartTime == 0) {
              buttonPressStartTime = now;
            } else if (now - buttonPressStartTime >= POWER_OFF_HOLD_TIME) {
              enterSleepMode();
              buttonActionHandled = true;
            }
          }
        } else {
          buttonPressStartTime = 0;
          buttonActionHandled = false;
        }
        if (fallState != Normal) break;
        
        imuBuffer[imuBufferIndex++] = myIMU.readFloatAccelX() * CONVERT_G_TO_MS2;
        imuBuffer[imuBufferIndex++] = myIMU.readFloatAccelY() * CONVERT_G_TO_MS2;
        imuBuffer[imuBufferIndex++] = myIMU.readFloatAccelZ() * CONVERT_G_TO_MS2;

        if (imuBufferIndex >= EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE) {
            // Fast pre-check (<0.2ms): skip heavy neural network unless a real impact peak exists.
            // This eliminates CPU lag for heart rate, BLE, and button polling during normal wear.
            const int totalSamples = EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE / 3;
            float peakMag = 0.0f;
            int peakIdx = 0;

            for (int s = 0; s < totalSamples; s++) {
                int base = s * 3;
                float mag = magnitude(imuBuffer[base], imuBuffer[base + 1], imuBuffer[base + 2]);
                if (mag > peakMag) {
                    peakMag = mag;
                    peakIdx = s;
                }
            }

            if (peakMag >= IMPACT_GATE_MS2) {
                signal_t signal;
                numpy::signal_from_buffer(imuBuffer, EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE, &signal);
                ei_impulse_result_t result = { 0 };
                EI_IMPULSE_ERROR err = run_classifier(&signal, &result, false);

                if (err == EI_IMPULSE_OK) {
                    float fallProb = 0.0f;
                    for (size_t ix = 0; ix < EI_CLASSIFIER_LABEL_COUNT; ix++) {
                        if (strcmp(result.classification[ix].label, FALL_LABEL) == 0) {
                            fallProb = result.classification[ix].value;
                        }
                    }

                    // Stage 2: Check for pre-impact free-fall dip within 600ms BEFORE peak
                    const int preWindow = (int)(0.60f * EI_CLASSIFIER_FREQUENCY);
                    int preStart = peakIdx - preWindow;
                    if (preStart < 0) preStart = 0;
                    float minPreMag = 99.0f;
                    for (int s = preStart; s < peakIdx; s++) {
                        int base = s * 3;
                        float mag = magnitude(imuBuffer[base], imuBuffer[base + 1], imuBuffer[base + 2]);
                        if (mag < minPreMag) minPreMag = mag;
                    }

                    // Stage 3: Require sustained multi-sample impact around peak (±150ms)
                    const int impactHalfWindow = (int)(0.15f * EI_CLASSIFIER_FREQUENCY);
                    int impStart = peakIdx - impactHalfWindow;
                    int impEnd   = peakIdx + impactHalfWindow;
                    if (impStart < 0) impStart = 0;
                    if (impEnd >= totalSamples) impEnd = totalSamples - 1;
                    int impactSamples = 0;
                    for (int s = impStart; s <= impEnd; s++) {
                        int base = s * 3;
                        float mag = magnitude(imuBuffer[base], imuBuffer[base + 1], imuBuffer[base + 2]);
                        if (mag >= SUSTAINED_IMPACT_MS2) impactSamples++;
                    }
                    const int minImpactSamples = 2;

                    bool passProb      = (fallProb > FALL_PROB_THRESHOLD);
                    bool passFreeFall  = (minPreMag <= FREEFALL_GATE_MS2);
                    bool passSustained = (impactSamples >= minImpactSamples);
                    bool validFall     = passProb && passFreeFall && passSustained;

                    if (Serial) {
                        Serial.print("[FALL] prob="); Serial.print(fallProb, 2);
                        Serial.print(" peak=");       Serial.print(peakMag, 1);
                        Serial.print(" preMin=");     Serial.print(minPreMag, 1);
                        Serial.print(" impN=");       Serial.print(impactSamples);
                        Serial.print(" -> ");         Serial.println(validFall ? "EMERGENCY" : "REJECTED");
                    }

                    if (validFall) {
                        // Jump straight to Emergency (user has 30s countdown + button/in-app cancel)
                        imuBufferIndex = 0;
                        fallState = Emergency;
                        ledRedState = false;
                        lastBlinkTime = now;
                        digitalWrite(LED_BLUE, HIGH);
                        digitalWrite(LED_GREEN, HIGH);
                        digitalWrite(LED_RED, LOW);
                        digitalWrite(MOTOR_PIN, HIGH);
                        break;
                    }
                }
            }
            
            int shiftAmount = (EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE / 8 / 3) * 3;
            if (shiftAmount < 3) shiftAmount = 3;
            int keepAmount = EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE - shiftAmount;
            
            for (int i = 0; i < keepAmount; i++) {
                imuBuffer[i] = imuBuffer[i + shiftAmount];
            }
            imuBufferIndex = keepAmount;
        }
        break;

      case Recovering:
        digitalWrite(LED_BLUE, HIGH);
        digitalWrite(LED_RED, LOW); 

        if (now - observationStartTime >= SETTLE_MS) {
          float mag = magnitude(myIMU.readFloatAccelX() * CONVERT_G_TO_MS2,
                                myIMU.readFloatAccelY() * CONVERT_G_TO_MS2,
                                myIMU.readFloatAccelZ() * CONVERT_G_TO_MS2);
          recoverySamples++;
          if (fabs(mag - 9.81f) > MOTION_DEV_MS2) activeSamples++;
        }

        if (digitalRead(BUTTON_PIN) == LOW) {
          if (!buttonActionHandled) {
            if (buttonPressStartTime == 0) {
              buttonPressStartTime = now; 
            } else if (now - buttonPressStartTime >= CANCEL_HOLD_TIME) {
              fallState = Normal; 
              digitalWrite(MOTOR_PIN, LOW); // Force motor OFF immediately
              buttonPressStartTime = 0;
              imuBufferIndex = 0; 
              buttonActionHandled = true;
            }
          }
        } else {
          buttonPressStartTime = 0; 
          buttonActionHandled = false;
          
          if (now - observationStartTime >= OBSERVATION_WINDOW) {
            float activeFrac = recoverySamples ? (float)activeSamples / recoverySamples : 0;
            if (Serial) {
              Serial.print("[RECOVERY] activeFrac="); Serial.print(activeFrac, 2);
              Serial.println(activeFrac > MAX_ACTIVE_FRACTION ? " -> AUTO-CANCELED" : " -> EMERGENCY");
            }
            if (activeFrac > MAX_ACTIVE_FRACTION) {
              fallState = Normal;
              imuBufferIndex = 0;
            } else {
              fallState = Emergency; 
              ledRedState = false;
              lastBlinkTime = now;
              digitalWrite(LED_BLUE, HIGH);
              digitalWrite(LED_GREEN, HIGH);
              digitalWrite(LED_RED, LOW);
              digitalWrite(MOTOR_PIN, HIGH);
            }
          }
        }
        break;

      case Emergency:
        digitalWrite(LED_BLUE, HIGH);
        digitalWrite(LED_GREEN, HIGH);

        if (now - lastBlinkTime >= 500) { 
          lastBlinkTime = now;
          ledRedState = !ledRedState;
          
          digitalWrite(LED_RED, ledRedState ? HIGH : LOW);
          digitalWrite(MOTOR_PIN, ledRedState ? LOW : HIGH);
        }
        
        if (digitalRead(BUTTON_PIN) == LOW) {
          if (!buttonActionHandled) {
            if (buttonPressStartTime == 0) {
              buttonPressStartTime = now; 
            } else if (now - buttonPressStartTime >= CANCEL_HOLD_TIME) {
              fallState = Normal; 
              digitalWrite(MOTOR_PIN, LOW); // Force motor OFF immediately
              buttonPressStartTime = 0;
              imuBufferIndex = 0; 
              buttonActionHandled = true;
            }
          }
        } else {
          buttonPressStartTime = 0; 
          buttonActionHandled = false;
        }
        break;

      // PING CHECK-IN STATE
      case Ping:
        digitalWrite(LED_RED, HIGH);
        digitalWrite(LED_GREEN, HIGH);

        if (now - lastBlinkTime >= 500) { 
          lastBlinkTime = now;
          ledRedState = !ledRedState; 
          
          digitalWrite(LED_BLUE, ledRedState ? HIGH : LOW);
          digitalWrite(MOTOR_PIN, ledRedState ? LOW : HIGH);
        }
        
        if (digitalRead(BUTTON_PIN) == LOW) {
          if (!buttonActionHandled) {
            if (buttonPressStartTime == 0) {
              buttonPressStartTime = now; 
            } else if (now - buttonPressStartTime >= 500) { 
              if (returnToSleepAfterPing) {
                returnToSleepAfterPing = false;
                enterSleepMode();
              } else {
                fallState = Normal; 
                buttonPressStartTime = 0;
                imuBufferIndex = 0;
                ledRedState = true;
                digitalWrite(MOTOR_PIN, LOW); // Force motor OFF immediately
                digitalWrite(LED_BLUE, LOW);
              }
              buttonActionHandled = true;
            }
          }
        } else {
          buttonPressStartTime = 0; 
          buttonActionHandled = false;
        }
        break;

      case Sleeping:
        digitalWrite(LED_RED, HIGH);
        digitalWrite(LED_GREEN, HIGH);
        digitalWrite(LED_BLUE, HIGH);
        digitalWrite(MOTOR_PIN, LOW);
        if (digitalRead(BUTTON_PIN) == LOW) {
          if (!buttonActionHandled) {
            if (buttonPressStartTime == 0) {
              buttonPressStartTime = now;
            } else if (now - buttonPressStartTime >= CANCEL_HOLD_TIME) {
              wakeFromSleep();
              buttonActionHandled = true;
            }
          }
        } else {
          buttonPressStartTime = 0;
          buttonActionHandled = false;
        }
        break;
    }
  }

  // 3. Listen for iOS Commands 
  if (rxCharacteristic.written()) {
    int length = rxCharacteristic.valueLength();
    const uint8_t* val = rxCharacteristic.value();
    String command = "";
    for (int i = 0; i < length; i++) {
      command += (char)val[i];
    }
    
    command.trim(); 
    
    if (command == "CANCEL") {
      if (fallState == Ping && returnToSleepAfterPing) {
        returnToSleepAfterPing = false;
        enterSleepMode();
        buttonActionHandled = false;
      } else {
        if (fallState == Sleeping) {
          particleSensor.wakeUp();
        }
        returnToSleepAfterPing = false;
        fallState = Normal;
        buttonPressStartTime = 0;
        buttonActionHandled = false;
        imuBufferIndex = 0;
        ledRedState = true;
        digitalWrite(MOTOR_PIN, LOW);   // Force motor pin LOW immediately upon BLE cancel
        digitalWrite(LED_BLUE, LOW);
        digitalWrite(LED_RED, HIGH);
        digitalWrite(LED_GREEN, HIGH);
      }
    } else if (command == "SOS") {
      if (fallState == Sleeping) {
        particleSensor.wakeUp();
      }
      returnToSleepAfterPing = false;
      fallState = Emergency;
      buttonPressStartTime = 0;
      buttonActionHandled = false;
      imuBufferIndex = 0;
      ledRedState = false;
      lastBlinkTime = now;
      digitalWrite(LED_BLUE, HIGH);
      digitalWrite(LED_GREEN, HIGH);
      digitalWrite(LED_RED, LOW);
      digitalWrite(MOTOR_PIN, HIGH);
    } else if (command == "PING") {
      if (fallState == Sleeping) {
        returnToSleepAfterPing = true;
      }
      fallState = Ping;
      lastSentFallState = Normal;
      buttonPressStartTime = 0;
      buttonActionHandled = false;
      ledRedState = false;
      lastBlinkTime = now;
      digitalWrite(LED_RED, HIGH);
      digitalWrite(LED_GREEN, HIGH);
      digitalWrite(LED_BLUE, LOW);
      digitalWrite(MOTOR_PIN, HIGH);
    } else if (command == "SLEEP") {
      returnToSleepAfterPing = false;
      enterSleepMode();
      buttonActionHandled = false;
    } else if (command == "WAKE") {
      returnToSleepAfterPing = false;
      wakeFromSleep();
      buttonActionHandled = false;
    }
  }

  // 4. Edge-Filtered BLE Transmission
  bool currentCharging = isDeviceCharging();
  bool stateChanged = (fallState != lastSentFallState);
  bool bpmChanged = (abs(currentBPM - lastSentBPM) >= 1.0);
  bool chargingChanged = (currentCharging != lastSentCharging);
  bool keepAlive = (now - lastKeepAliveTime >= KEEP_ALIVE_INTERVAL);

  if (stateChanged || bpmChanged || chargingChanged || keepAlive) {
    lastKeepAliveTime = now;
    lastSentFallState = fallState;
    lastSentBPM = currentBPM;
    lastSentCharging = currentCharging;
    
    char msg[48];
    snprintf(msg, sizeof(msg), "BPM:%.1f|State:%d|Bat:%d|Chg:%d\n", currentBPM, fallState, getBatteryPercentage(), currentCharging ? 1 : 0);

    if (central && txCharacteristic.subscribed()) {
      txCharacteristic.writeValue(msg);
    }
  }
}