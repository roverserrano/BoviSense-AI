#pragma once

#include "bridge_display.h"

namespace bridge {
// HD44780 16x2 + PCF8574, same pin mapping as LiquidCrystal_I2C:
// P0=RS, P1=RW (always low), P2=E, P3=backlight, P4..P7=data.
// No delays, allocation, threads or calls from BLE callbacks. One bounded
// I2C transaction per poll; a missing LCD never disables BLE or LoRa.
template <typename Bus> class Lcd16x2 {
 public:
  explicit Lcd16x2(Bus &bus) : bus_(bus) {}
  void begin(uint32_t now, int sda = 21, int scl = 22) {
    enabled_ = bus_.begin(sda, scl, 100000);
    bus_.setTimeOut(3);
    due_ = now;
  }
  bool online() const { return phase_ == Phase::Ready; }

  void poll(uint32_t now, const DisplayFrame &target) {
    if (!enabled_ || !elapsed(now, due_, wait_)) return;
    if (phase_ == Phase::ProbeFirst || phase_ == Phase::ProbeSecond) {
      address_ = phase_ == Phase::ProbeFirst ? 0x27 : 0x3F;
      bus_.beginTransmission(address_);
      if (bus_.endTransmission() == 0) {
        phase_ = Phase::Init;
        initStep_ = 0;
        due_ = now;
        wait_ = 50;  // Power-up wait, without blocking the bridge.
      } else if (phase_ == Phase::ProbeFirst) {
        phase_ = Phase::ProbeSecond;
        wait_ = 0;
      } else offline(now);
      return;
    }
    if (phase_ == Phase::Init) {
      static const uint8_t commands[] = {0x28, 0x08, 0x01, 0x06, 0x0C};
      if (outputLength_ != 0) {
        flush(now);
        return;
      }
      action_ = Action::Initialize;
      if (initStep_ < 4) {
        const uint8_t nibble = initStep_ == 3 ? 0x20 : 0x30;
        queueNibble(nibble);
      } else queueByte(commands[initStep_ - 4], false);
      flush(now);
      return;
    }
    if (outputLength_ != 0) { flush(now); return; }
    for (uint8_t row = 0; row < 2; ++row) {
      for (uint8_t col = 0; col < 16; ++col) {
        if (shown_[row][col] == target.lines[row][col]) continue;
        pendingRow_ = row;
        pendingCol_ = col;
        if (cursorRow_ != row || cursorCol_ != col) {
          action_ = Action::Cursor;
          queueByte(0x80 | (row == 0 ? col : 0x40 + col), false);
        } else {
          action_ = Action::Character;
          pendingChar_ = target.lines[row][col];
          queueByte(static_cast<uint8_t>(pendingChar_), true);
        }
        flush(now);
        return;
      }
    }
  }

 private:
  enum class Phase { ProbeFirst, ProbeSecond, Init, Ready };
  enum class Action { Initialize, Cursor, Character };
  void flush(uint32_t now) {
    bus_.beginTransmission(address_);
    // One PCF8574 port byte per transaction, including compatible expanders
    // that do not latch successive bytes from the same transaction.
    const bool written = bus_.write(output_[outputIndex_]) == 1;
    const bool acknowledged = bus_.endTransmission() == 0;
    if (!written || !acknowledged) { offline(now); return; }
    due_ = now;
    wait_ = 1;
    if (++outputIndex_ != outputLength_) return;
    outputLength_ = outputIndex_ = 0;
    if (action_ == Action::Initialize) {
      wait_ = initStep_ == 0 ? 5 : initStep_ == 6 ? 3 : 1;
      if (++initStep_ == 9) {
        phase_ = Phase::Ready;
        memset(shown_, 0x7F, sizeof(shown_));
        cursorRow_ = 255;
      }
    } else if (action_ == Action::Cursor) {
      cursorRow_ = pendingRow_;
      cursorCol_ = pendingCol_;
    } else {
      shown_[pendingRow_][pendingCol_] = pendingChar_;
      if (++cursorCol_ == 16) cursorRow_ = 255;
    }
  }
  void queueNibble(uint8_t value) {
    value |= 0x08;
    const uint8_t values[] = {value, static_cast<uint8_t>(value | 0x04), value};
    memcpy(output_, values, sizeof(values));
    outputLength_ = sizeof(values);
  }
  void queueByte(uint8_t value, bool data) {
    const uint8_t high = (value & 0xF0) | 0x08 | (data ? 1 : 0);
    const uint8_t low = (value << 4) | 0x08 | (data ? 1 : 0);
    const uint8_t values[] = {high, static_cast<uint8_t>(high | 0x04), high,
                              low, static_cast<uint8_t>(low | 0x04), low};
    memcpy(output_, values, sizeof(values));
    outputLength_ = sizeof(values);
  }
  void offline(uint32_t now) {
    phase_ = Phase::ProbeFirst;
    due_ = now;
    wait_ = 30000;
    outputLength_ = outputIndex_ = 0;
  }

  Bus &bus_;
  Phase phase_ = Phase::ProbeFirst;
  bool enabled_ = false;
  uint8_t address_ = 0x27;
  uint8_t initStep_ = 0;
  uint8_t cursorRow_ = 255, cursorCol_ = 0;
  uint32_t due_ = 0, wait_ = 0;
  char shown_[2][16] = {};
  uint8_t output_[6] = {};
  uint8_t outputLength_ = 0, outputIndex_ = 0;
  uint8_t pendingRow_ = 0, pendingCol_ = 0;
  char pendingChar_ = ' ';
  Action action_ = Action::Initialize;
};
}  // namespace bridge
