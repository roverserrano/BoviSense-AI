#include "../esp32/bridge_hotspot_lora_discovery/bridge_lcd.h"
#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

#define CHECK(condition) do { if (!(condition)) { std::cerr << "Fallo linea " << __LINE__ << ": " << #condition << '\n'; std::exit(1); } } while (0)
const std::string id(32, 'a'), session(32, 'b'), mac(32, 'c');
std::string command(char code) {
  return "C1|" + id + "|2000000060|" + code + "|" + ((code == 'H' || code == 'P') ? "-" : session) + "|" + mac;
}
std::string reply(char code, const char *status, const char *count = "-") {
  return "R1|" + id + "|" + ((code == 'H' || code == 'P') ? "-" : session) + "|" + status + "|" + count + "|2000000000|-|" + mac;
}
void matches(const bridge::DisplayFrame &frame, const char *first, const char *second) {
  bridge::DisplayFrame expected;
  expected.line(0, first); expected.line(1, second);
  CHECK(strcmp(frame.lines[0], expected.lines[0]) == 0);
  CHECK(strcmp(frame.lines[1], expected.lines[1]) == 0);
  for (const auto &line : frame.lines) {
    CHECK(strlen(line) == 16);
    for (size_t i = 0; i < 16; ++i) CHECK(line[i] >= 32 && line[i] <= 126);
  }
}

// PCF8574 + HD44780 double, not just a write counter: reconstructs the actual
// enable pulses, 4-bit commands, DDRAM addressing and characters on both rows.
struct FakeBus {
  bool present = true, fourBit = false, upper = true;
  uint8_t address = 0, installedAddress = 0x27, port = 0, high = 0, cursor = 0;
  uint16_t timeout = 0;
  unsigned calls = 0, clears = 0;
  char memory[128] = {};
  std::vector<uint8_t> values;
  bool begin(int sda, int scl, uint32_t speed) {
    CHECK(sda == 21 && scl == 22 && speed == 100000);
    memset(memory, ' ', sizeof(memory));
    return true;
  }
  void setTimeOut(uint16_t value) { timeout = value; }
  void beginTransmission(uint8_t value) { address = value; values.clear(); }
  size_t write(uint8_t value) { values.push_back(value); return 1; }
  uint8_t endTransmission() {
    ++calls;
    if (!present || address != installedAddress) return 2;
    CHECK(values.size() <= 1);  // Works even with single-byte-only expanders.
    for (const uint8_t value : values) {
      if ((port & 4) && !(value & 4)) {
        const uint8_t nibble = value & 0xF0;
        if (!fourBit) {
          if (nibble == 0x20) { fourBit = true; upper = true; }
        } else if (upper) { high = nibble; upper = false; }
        else {
          const uint8_t byte = high | (nibble >> 4);
          upper = true;
          if (value & 1) memory[cursor++ & 0x7F] = static_cast<char>(byte);
          else if (byte & 0x80) cursor = byte & 0x7F;
          else if (byte == 1) { ++clears; memset(memory, ' ', sizeof(memory)); cursor = 0; }
        }
      }
      port = value;
    }
    return 0;
  }
};

void advance(bridge::Lcd16x2<FakeBus> &lcd, FakeBus &bus, uint32_t &now, const bridge::DisplayFrame &frame, unsigned steps = 1000) {
  for (unsigned i = 0; i < steps; ++i, ++now) {
    const auto before = bus.calls;
    lcd.poll(now, frame);
    CHECK(bus.calls - before <= 1);  // Radio gets control between port writes.
  }
}
void screen(const FakeBus &bus, const bridge::DisplayFrame &frame) {
  CHECK(memcmp(bus.memory, frame.lines[0], 16) == 0);
  CHECK(memcmp(bus.memory + 0x40, frame.lines[1], 16) == 0);
}

int main(int argc, char **argv) {
  bridge::FarmerDisplay display;
  matches(display.frame(0), "BoviSense AI", "Encendiendo...");
  display.waiting();
  matches(display.frame(0), "Iniciando equipo", "Conecta tu app");
  display.radio(true);
  display.connection(true);
  display.command(command('H').c_str());
  matches(display.frame(0), "1. Conectando", "Espera...");
  display.response(command('H').c_str(), reply('H', "IDLE").c_str(), 0);
  matches(display.frame(0), "1. Conectado", "Prepara en app");
  display.command(command('P').c_str());
  matches(display.frame(0), "2. Preparando", "Espera...");
  display.response(command('P').c_str(), reply('P', "READY").c_str(), 0);
  matches(display.frame(0), "2. Equipo listo", "Pulsa Iniciar");
  display.command(command('S').c_str());
  matches(display.frame(0), "3. Iniciando", "Espera...");
  display.response(command('S').c_str(), reply('S', "STARTED").c_str(), 100);
  matches(display.frame(100), "3. Contando", "Parcial: --");
  display.command(command('Q').c_str());
  display.response(command('Q').c_str(), reply('Q', "RUNNING", "0").c_str(), 100);
  matches(display.frame(100), "3. Contando", "Parcial: 0");
  display.response(command('Q').c_str(), reply('Q', "RUNNING", "1000000").c_str(), 100);
  matches(display.frame(100), "3. Contando", "Parcial: 1000000");
  display.command(command('Q').c_str());
  display.command(("A1|" + id + "|0123456789abcdef|" + mac).c_str());
  matches(display.frame(100), "3. Contando", "Parcial: 1000000");
  matches(display.frame(30100), "Sin actualizar", "Ultimo: 1000000");
  display.connection(false);
  matches(display.frame(30100), "Telefono fuera", "Reconecta la app");
  display.connection(true);
  display.response(command('Q').c_str(), reply('Q', "RUNNING", "118").c_str(), 30200);
  matches(display.frame(30200), "3. Contando", "Parcial: 118");
  display.response(command('Q').c_str(), reply('Q', "RUNNING").c_str(), 30201);
  matches(display.frame(30201), "Sin actualizar", "Ultimo: 118");
  display.response(command('Q').c_str(), reply('Q', "RUNNING", "118").c_str(), 30202);
  const auto active = display.frame(30202);
  display.command(command('T').c_str());
  matches(display.frame(30202), "4. Finalizando", "Espera...");
  display.response(command('T').c_str(), reply('T', "STOPPED", "118").c_str(), 30300);
  matches(display.frame(30300), "4. Guarda en app", "Total: 118");
  const auto final = display.frame(30300);
  display.response(command('Q').c_str(), reply('H', "IDLE").c_str(), 30400);
  matches(display.frame(30400), "4. Guarda en app", "Total: 118");  // Wrong session ignored.
  display.response(command('R').c_str(), reply('R', "RESULT").c_str(), 30400);
  matches(display.frame(30400), "4. Guarda en app", "Revisa la app");  // Unknown is not zero.
  display.response(command('Q').c_str(), reply('Q', "ERROR").c_str(), 30400);
  matches(display.frame(30400), "Conteo con error", "Revisa la app");
  display.error("jetson_response_timeout");
  matches(display.frame(30400), "Sin respuesta", "Revisa la app");
  display.error("bridge_queue_full");
  matches(display.frame(30400), "Equipo ocupado", "Revisa la app");
  display.radio(false);
  matches(display.frame(30400), "Equipo no listo", "Reintentando...");

  for (uint8_t address : {0x27, 0x3F}) {
    FakeBus bus;
    bus.installedAddress = address;
    bridge::Lcd16x2<FakeBus> lcd(bus);
    uint32_t now = UINT32_MAX - 100;
    lcd.begin(now);
    CHECK(bus.timeout == 3);
    advance(lcd, bus, now, active);
    CHECK(lcd.online());
    screen(bus, active);
    CHECK(bus.clears == 1);
    const auto before = bus.calls;
    advance(lcd, bus, now, active);
    CHECK(bus.calls == before);  // No clearing or flickering on unchanged polls.
    advance(lcd, bus, now, final);
    screen(bus, final);
    CHECK(bus.clears == 1);
    bus.present = false;
    advance(lcd, bus, now, active, 50);
    CHECK(!lcd.online());
    const auto failed = bus.calls;
    advance(lcd, bus, now, active, 1000);
    CHECK(bus.calls == failed);  // Failed panel cannot monopolize the bus.
    bus.present = true;
    advance(lcd, bus, now, final, 31000);
    CHECK(lcd.online());
    screen(bus, final);
  }
  FakeBus absent;
  absent.present = false;
  bridge::Lcd16x2<FakeBus> optional(absent);
  uint32_t now = 0;
  optional.begin(now);
  advance(optional, absent, now, final);
  CHECK(!optional.online());
  CHECK(absent.calls == 2);  // Probes only 0x27 and 0x3F, no full bus scan.
  if (argc > 1 && std::string(argv[1]) == "--preview") {
    for (const auto &frame : {active, final}) std::cout << frame.lines[0] << '\n' << frame.lines[1] << '\n';
  }
  std::cout << "OK: pasos, conteo, datos ausentes, reconexion, I2C acotado y LCD opcional\n";
}
