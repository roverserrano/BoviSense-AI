#pragma once

#include <stdio.h>
#include <stdlib.h>
#include "bridge_protocol.h"

namespace bridge {
// Presentation only: a correlated radio reply is NOT backend authentication
// or confirmation that the result was saved. Those checks remain in the app.
struct DisplayFrame {
  char lines[2][17] = {};
  void line(size_t row, const char *text) {
    const size_t size = strlen(text);
    for (size_t i = 0; i < 16; ++i) lines[row][i] = i < size ? text[i] : ' ';
    lines[row][16] = '\0';
  }
};

class FarmerDisplay {
 public:
  enum class Stage { Boot, Phone, Connecting, Ready, Preparing, Prepared,
                     Starting, Counting, Finishing, Finished, Disconnected,
                     Radio, NoReply, Busy, Error, Fatal };

  void waiting() { stage_ = Stage::Phone; }
  void fatal() { stage_ = Stage::Fatal; }
  void connection(bool connected) {
    connected_ = connected;
    stage_ = connected ? Stage::Connecting : Stage::Disconnected;
  }
  void radio(bool ready) {
    radioReady_ = ready;
    if (!ready) stage_ = Stage::Radio;
    else if (stage_ == Stage::Radio) stage_ = connected_ ? Stage::Connecting : Stage::Phone;
  }
  void error(const char *reason) {
    if (strcmp(reason, "lora_not_ready") == 0) stage_ = Stage::Radio;
    else if (strcmp(reason, "bridge_busy_waiting_lora") == 0 || strcmp(reason, "bridge_queue_full") == 0) stage_ = Stage::Busy;
    else stage_ = Stage::NoReply;
  }

  void command(const char *frame) {
    Envelope envelope;
    if (!commandEnvelope(frame, envelope)) return;
    if (envelope.kind != 'C') {
      // A clock refresh must not replace a running count or a final result.
      if (stage_ != Stage::Counting && stage_ != Stage::Finishing && stage_ != Stage::Finished) stage_ = Stage::Connecting;
      return;
    }
    char copy[COMMAND_LIMIT + 1];
    strcpy(copy, frame);
    char *fields[6];
    if (!split(copy, fields, 6)) return;
    switch (fields[3][0]) {
      case 'H':
        if (stage_ != Stage::Counting && stage_ != Stage::Prepared && stage_ != Stage::Finished) stage_ = Stage::Connecting;
        break;
      case 'P': stage_ = Stage::Preparing; break;
      case 'S': stage_ = Stage::Starting; countKnown_ = countFresh_ = false; break;
      case 'T': stage_ = Stage::Finishing; break;
      // Polling does not mean the count restarted or became zero.
      case 'Q': case 'R': break;
    }
  }

  void response(const char *commandFrame, const char *frame, uint32_t now) {
    Envelope commandIds, responseIds;
    if (!commandEnvelope(commandFrame, commandIds) || !responseEnvelope(frame, responseIds) ||
        commandIds.kind != responseIds.kind || strcmp(commandIds.request, responseIds.request) != 0 ||
        strcmp(commandIds.session, responseIds.session) != 0) return;
    if (responseIds.kind != 'C') return;  // H confirms readiness after bootstrap.
    char copy[RESPONSE_LIMIT + 1];
    strcpy(copy, frame);
    char *fields[8];
    if (!split(copy, fields, 8)) return;
    const char *status = fields[3];
    lastReply_ = now;
    if (strcmp(status, "STARTED") == 0 || strcmp(status, "RUNNING") == 0) {
      stage_ = Stage::Counting;
      countFresh_ = strcmp(fields[4], "-") != 0 && strtoul(fields[4], nullptr, 10) <= 1000000UL;
      if (countFresh_) {
        count_ = static_cast<uint32_t>(strtoul(fields[4], nullptr, 10));
        countKnown_ = true;
      }
    } else if (strcmp(status, "STOPPED") == 0 || strcmp(status, "RESULT") == 0) {
      stage_ = Stage::Finished;
      countKnown_ = strcmp(fields[4], "-") != 0 && strtoul(fields[4], nullptr, 10) <= 1000000UL;
      if (countKnown_) count_ = static_cast<uint32_t>(strtoul(fields[4], nullptr, 10));
    } else if (strcmp(status, "ERROR") == 0) stage_ = Stage::Error;
    else if (strcmp(status, "BUSY") == 0) stage_ = Stage::Busy;
    else if (strcmp(status, "READY") == 0) stage_ = Stage::Prepared;
    else if (strcmp(status, "IDLE") == 0) {
      if (stage_ != Stage::Prepared) stage_ = Stage::Ready;
      countKnown_ = countFresh_ = false;
    }
  }

  DisplayFrame frame(uint32_t now) const {
    DisplayFrame out;
    const char *first = "BoviSense AI", *second = "Encendiendo...";
    char value[32] = {};
    switch (stage_) {
      case Stage::Boot: break;
      case Stage::Phone: first = radioReady_ ? "BoviSense listo" : "Iniciando equipo"; second = "Conecta tu app"; break;
      case Stage::Connecting: first = "1. Conectando"; second = "Espera..."; break;
      case Stage::Ready: first = "1. Conectado"; second = "Prepara en app"; break;
      case Stage::Preparing: first = "2. Preparando"; second = "Espera..."; break;
      case Stage::Prepared: first = "2. Equipo listo"; second = "Pulsa Iniciar"; break;
      case Stage::Starting: first = "3. Iniciando"; second = "Espera..."; break;
      case Stage::Counting:
        first = "3. Contando";
        if (elapsed(now, lastReply_, 30000) || (countKnown_ && !countFresh_)) {
          first = "Sin actualizar";
          if (countKnown_) snprintf(value, sizeof(value), "Ultimo: %lu", static_cast<unsigned long>(count_));
          else snprintf(value, sizeof(value), "Revisa la app");
        } else if (countKnown_) snprintf(value, sizeof(value), "Parcial: %lu", static_cast<unsigned long>(count_));
        else snprintf(value, sizeof(value), "Parcial: --");
        second = value;
        break;
      case Stage::Finishing: first = "4. Finalizando"; second = "Espera..."; break;
      case Stage::Finished:
        first = "4. Guarda en app";
        if (countKnown_) snprintf(value, sizeof(value), "Total: %lu", static_cast<unsigned long>(count_));
        else snprintf(value, sizeof(value), "Revisa la app");
        second = value;
        break;
      case Stage::Disconnected: first = "Telefono fuera"; second = "Reconecta la app"; break;
      case Stage::Radio: first = "Equipo no listo"; second = "Reintentando..."; break;
      case Stage::NoReply: first = "Sin respuesta"; second = "Revisa la app"; break;
      case Stage::Busy: first = "Equipo ocupado"; second = "Revisa la app"; break;
      case Stage::Error: first = "Conteo con error"; second = "Revisa la app"; break;
      case Stage::Fatal: first = "Error del equipo"; second = "Reinicia equipo"; break;
    }
    out.line(0, first);
    out.line(1, second);
    return out;
  }

 private:
  Stage stage_ = Stage::Boot;
  bool connected_ = false;
  bool radioReady_ = false;
  bool countKnown_ = false;
  bool countFresh_ = false;
  uint32_t count_ = 0;
  uint32_t lastReply_ = 0;
};
}  // namespace bridge
