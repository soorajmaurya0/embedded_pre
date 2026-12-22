#!/bin/bash
##!/bin/bash
#!/bin/bash

SPI_DEV="1e631000.spi"
SPI_PATH="/sys/bus/platform/drivers/spi-aspeed-smc"

# When bound, the driver folder contains a link named after the device
if [ -e "$SPI_PATH/$SPI_DEV" ]; then
    echo "$SPI_DEV already bound to spi-aspeed-smc"
else
    echo "Binding $SPI_DEV to spi-aspeed-smc"
    echo -n "$SPI_DEV" > "$SPI_PATH/bind"
    sleep 1

    if [ -e "$SPI_PATH/$SPI_DEV" ]; then
        echo "Bind successful"
    else
        echo "Bind failed"
        exit 1
    fi
fi

DIR="$1"

if [ -z "$DIR" ] || [ ! -d "$DIR" ]; then
    echo "Invalid or missing directory: $DIR"
    exit 1
fi

bios_image=""

for f in "$DIR"/*.fd; do
    if [ -f "$f" ]; then
        bios_image=$(basename "$f")
        break
    fi
done

if [ -z "$bios_image" ]; then
    echo "No .fd file found in $DIR"
    exit 1
fi

IMAGE_FILE="$DIR/$bios_image"

echo "Bios image is $IMAGE_FILE"
# Host BIOS update for evb-ast2600.
# Invoked by obmc-flash-host-bios@<versionId>.service
#
# Usage: bios-update.sh <image-dir | versionId>
#

set -o pipefail

# ---- Platform config (override via /etc/default/bios-update) ---------------
BIOS_MTD_NAMES="pnor bios"          # mtd labels to look for in /proc/mtd
SPI_DEV="1e630000.spi"              # AST2600 SPI1 (host BIOS flash)
SPI_DRIVERS="spi-aspeed-smc aspeed-smc"
POWER_OFF_TIMEOUT=60                # seconds
# Optional BMC/host SPI mux GPIO: "<gpio-line-name> <value-for-BMC>"
# e.g. SPI_MUX_GPIO="BMC_SPI_SEL 1"  (not present on EVB)
SPI_MUX_GPIO=""
# -----------------------------------------------------------------------------

[ -f /etc/default/bios-update ] && . /etc/default/bios-update

log() { echo "bios-update: $*"; }
die() { echo "bios-update: ERROR: $*" >&2; cleanup; exit 1; }

CHASSIS_SVC="xyz.openbmc_project.State.Chassis"
CHASSIS_OBJ="/xyz/openbmc_project/state/chassis0"
CHASSIS_IF="xyz.openbmc_project.State.Chassis"

BOUND_DRIVER=""
MUX_SET=0

cleanup() {
    if [ -n "$BOUND_DRIVER" ]; then
        log "unbinding $SPI_DEV from $BOUND_DRIVER"
        echo -n "$SPI_DEV" > "/sys/bus/platform/drivers/$BOUND_DRIVER/unbind" 2>/dev/null
        BOUND_DRIVER=""
    fi
    if [ "$MUX_SET" -eq 1 ]; then
        set -- $SPI_MUX_GPIO
        local v=$(( 1 - $2 ))
        log "returning SPI mux to host ($1=$v)"
        gpioset "$(gpiofind "$1")=$v" 2>/dev/null
        MUX_SET=0
    fi
}
trap cleanup INT TERM

power_state() {
    busctl get-property "$CHASSIS_SVC" "$CHASSIS_OBJ" "$CHASSIS_IF" \
        CurrentPowerState 2>/dev/null | awk -F'"' '{print $2}' | awk -F. '{print $NF}'
}

host_power_off() {
    local st
    st=$(power_state)
    [ "$st" = "Off" ] && { log "host already off"; return 0; }

    log "host power state '$st', requesting off"
    busctl set-property "$CHASSIS_SVC" "$CHASSIS_OBJ" "$CHASSIS_IF" \
        RequestedPowerTransition s \
        "xyz.openbmc_project.State.Chassis.Transition.Off" \
        || die "failed to request chassis off"

    for _ in $(seq "$POWER_OFF_TIMEOUT"); do
        [ "$(power_state)" = "Off" ] && { log "host off"; return 0; }
        sleep 1
    done
    die "host did not power off within ${POWER_OFF_TIMEOUT}s"
}

find_mtd() {
    local n
    for n in $BIOS_MTD_NAMES; do
        grep "\"$n\"" /proc/mtd | cut -d: -f1 | head -n1 | grep . && return 0
    done
    return 1
}

bind_spi() {
    local d
    for d in $SPI_DRIVERS; do
        [ -d "/sys/bus/platform/drivers/$d" ] || continue
        [ -e "/sys/bus/platform/drivers/$d/$SPI_DEV" ] && return 0
        log "binding $SPI_DEV to $d"
        if echo -n "$SPI_DEV" > "/sys/bus/platform/drivers/$d/bind"; then
            BOUND_DRIVER="$d"
            sleep 1
            return 0
        fi
    done
    return 1
}

# ---- main -------------------------------------------------------------------
[ $# -eq 1 ] || die "usage: $0 <image-dir|versionId>"

IMG_DIR="$1"
[ -d "$IMG_DIR" ] || IMG_DIR="/tmp/images/$1"
[ -d "$IMG_DIR" ] || die "image dir not found: $1"

IMAGE=$(find "$IMG_DIR" -maxdepth 1 -type f \
        ! -name MANIFEST ! -name '*.sig' ! -name 'publickey' \
        ! -name '*.txt' | head -n1)
[ -n "$IMAGE" ] || die "no BIOS image in $IMG_DIR"
log "image: $IMAGE ($(stat -c %s "$IMAGE") bytes)"

host_power_off

if [ -n "$SPI_MUX_GPIO" ]; then
    set -- $SPI_MUX_GPIO
    log "switching SPI mux to BMC ($1=$2)"
    gpioset "$(gpiofind "$1")=$2" || die "failed to set SPI mux"
    MUX_SET=1
fi

MTD=$(find_mtd)
if [ -z "$MTD" ]; then
    bind_spi || die "cannot bind $SPI_DEV"
    MTD=$(find_mtd) || die "BIOS mtd ($BIOS_MTD_NAMES) not found"
fi

MTD_SIZE=$((16#$(grep "^$MTD:" /proc/mtd | awk '{print $2}')))
IMG_SIZE=$(stat -c %s "$IMAGE")
[ "$IMG_SIZE" -le "$MTD_SIZE" ] || \
    die "image ($IMG_SIZE) larger than /dev/$MTD ($MTD_SIZE)"

log "flashing /dev/$MTD"
flashcp -v "$IMAGE" "/dev/$MTD" || die "flashcp failed"

cleanup
log "BIOS update complete"
exit 0
--- a/drivers/soc/aspeed/aspeed-uart-routing.c
+++ b/drivers/soc/aspeed/aspeed-uart-routing.c
@@ -14,6 +14,11 @@
 /* register offsets */
 #define HICR9	0x98
 #define HICRA	0x9c
+
+#define HICRA_IO1_SEL		GENMASK(2, 0)	/* 0 = UART1 */
+#define HICR9_UART10_SEL	GENMASK(15, 12)	/* 0 = IO10 */
+#define HICR9_UART1_EN		BIT(4)		/* enable UART1 path (board specific) */
+
 /* attributes options */
 #define UART_ROUTING_IO1	"io1"
 #define UART_ROUTING_IO2	"io2"
@@ -540,6 +545,22 @@ static int aspeed_uart_routing_probe(struct platform_device *pdev)
 	if (rc)
 		return rc;
 
+	/*
+	 * Board default for AST2600 host serial console bridge:
+	 *   IO1  ← UART1
+	 *   UART10 ← IO10
+	 *   HICR9[4] enables the UART1 path (verified on this platform)
+	 */
+	if (of_device_is_compatible(dev->of_node, "aspeed,ast2600-uart-routing")) {
+		int ret;
+
+		ret = regmap_update_bits(uart_routing->map, HICRA, HICRA_IO1_SEL, 0);
+		if (ret)
+			dev_warn(dev, "failed to set HICRA IO1←UART1: %d\n", ret);
+
+		ret = regmap_update_bits(uart_routing->map, HICR9,
+					 HICR9_UART10_SEL | HICR9_UART1_EN,
+					 HICR9_UART1_EN);
+		if (ret)
+			dev_warn(dev, "failed to set HICR9 UART10/UART1_EN: %d\n", ret);
+	}
+
 	dev_set_drvdata(dev, uart_routing);


{
    "gpio_configs": [
        {
            "Name": "PowerOut",
            "LineName": "POWER_OUT",
            "Type": "GPIO",
            "Polarity": "ActiveLow"
        },
        {
            "Name": "PowerOk",
            "LineName": "PS_PWROK",
            "Type": "GPIO",
            "Polarity": "ActiveHigh"
        },
        {
            "Name": "ResetOut",
            "LineName": "RESET_OUT",
            "Type": "GPIO",
            "Polarity": "ActiveLow"
        },
        {
            "Name": "PostComplete",
            "LineName": "POST_COMPLETE",
            "Type": "GPIO",
            "Polarity": "ActiveHigh"
        }
    ],
    "timing_configs": {
        "PowerPulseMs": 4000,
        "ForceOffPulseMs": 15000,
        "ResetPulseMs": 500,
        "PowerCycleMs": 5000,
        "PsPowerOKWatchdogMs": 8000,
        "GracefulPowerOffS": 300,
        "WarmResetCheckMs": 500,
        "PowerOffSaveMs": 7000
    }
}




From f68eea2a4b0a4678e0a878f1b358460df146ae05 Mon Sep 17 00:00:00 2001
From: debug <debug@local>
Date: Sat, 12 Dec 2026 19:07:11 +0530
Subject: [PATCH] DEBUG: log x86-power-control pin states and timings

Upstream-Status: Inappropriate [debug only]
---
 src/power_control.cpp | 34 +++++++++++++++++++++++++++++++++-
 1 file changed, 33 insertions(+), 1 deletion(-)

diff --git a/src/power_control.cpp b/src/power_control.cpp
index 8bb0896..ba47dae 100644
--- a/src/power_control.cpp
+++ b/src/power_control.cpp
@@ -28,6 +28,7 @@
 #include <phosphor-logging/lg2.hpp>
 #include <sdbusplus/asio/object_server.hpp>
 
+#include <chrono>
 #include <filesystem>
 #include <fstream>
 #include <optional>
@@ -199,6 +200,15 @@ static boost::asio::posix::stream_descriptor nmiButtonEvent(io);
 static gpiod::line idButtonLine;
 static boost::asio::posix::stream_descriptor idButtonEvent(io);
 static gpiod::line postCompleteLine;
+
+// DEBUG: dump raw input pin levels
+static void dbgPins(const char* where)
+{
+    int pwrOk = psPowerOKLine ? psPowerOKLine.get_value() : -1;
+    int postC = postCompleteLine ? postCompleteLine.get_value() : -1;
+    lg2::info("DBG[{WHERE}] PS_PWROK raw={PWROK} POST_COMPLETE raw={POSTC}",
+              "WHERE", where, "PWROK", pwrOk, "POSTC", postC);
+}
 static boost::asio::posix::stream_descriptor postCompleteEvent(io);
 static gpiod::line nmiOutLine;
 static gpiod::line slotPowerLine;
@@ -611,6 +621,7 @@ static void setPowerState(const PowerState state)
 {
     powerState = state;
     logStateTransition(state);
+    dbgPins("setPowerState");
 
     hostIface->set_property("CurrentHostState",
                             std::string(getHostState(powerState)));
@@ -1231,6 +1242,8 @@ static bool setGPIOOutput(const std::string& name, const int value,
 
     lg2::info("{GPIO_NAME} set to {GPIO_VALUE}", "GPIO_NAME", name,
               "GPIO_VALUE", value);
+    lg2::info("DBG {GPIO_NAME} readback after set = {RB}", "GPIO_NAME", name,
+              "RB", gpioLine.get_value());
     return true;
 }
 
@@ -1284,13 +1297,26 @@ static int setGPIOOutputForMs(const ConfigData& config, const int value,
         return -1;
     }
     const std::string name = config.lineName;
+    const auto dbgStart = std::chrono::steady_clock::now();
+    lg2::info("DBG {GPIO_NAME} pulse requested: value={VAL} durationMs={MS}",
+              "GPIO_NAME", name, "VAL", value, "MS", durationMs);
 
     gpioAssertTimer.expires_after(std::chrono::milliseconds(durationMs));
     gpioAssertTimer.async_wait(
-        [gpioLine, value, name](const boost::system::error_code ec) {
+        [gpioLine, value, name, dbgStart](const boost::system::error_code ec) {
+            auto heldMs = std::chrono::duration_cast<std::chrono::milliseconds>(
+                              std::chrono::steady_clock::now() - dbgStart)
+                              .count();
+            lg2::info(
+                "DBG {GPIO_NAME} before release raw={RB} heldMs={HELD} ec={EC}",
+                "GPIO_NAME", name, "RB", gpioLine.get_value(), "HELD", heldMs,
+                "EC", ec.message());
             // Set the GPIO line back to the opposite value
             gpioLine.set_value(!value);
             lg2::info("{GPIO_NAME} released", "GPIO_NAME", name);
+            lg2::info("DBG {GPIO_NAME} after release raw={RB}", "GPIO_NAME",
+                      name, "RB", gpioLine.get_value());
+            dbgPins("pulseReleased");
             if (ec)
             {
                 // operation_aborted is expected if timer is canceled before
@@ -1440,6 +1466,7 @@ static void gracefulPowerOffTimerStart()
             return;
         }
         lg2::info("Graceful power-off timer completed");
+        dbgPins("gracefulTimerExpired");
         sendPowerControlEvent(Event::gracefulPowerOffTimerExpired);
     });
 }
@@ -2022,6 +2049,9 @@ static void powerStateCheckForWarmReset(const Event event)
 
 static void psPowerOKHandler(bool state)
 {
+    lg2::info("DBG PS_PWROK edge raw={STATE} polarity={POL}", "STATE",
+              static_cast<int>(state), "POL",
+              static_cast<int>(powerOkConfig.polarity));
     Event powerControlEvent = (state == powerOkConfig.polarity)
                                   ? Event::psPowerOKAssert
                                   : Event::psPowerOKDeAssert;
@@ -2493,6 +2523,8 @@ static int loadConfigValues()
         {
             timerValue = timers[key.c_str()];
         }
+        lg2::info("DBG timer {KEY} = {VAL}{SRC}", "KEY", key, "VAL", timerValue,
+                  "SRC", timers.contains(key.c_str()) ? "" : " (DEFAULT)");
     }
 
     // If "events_configs" key is not in json config, fallback to null
-- 
2.43.0

--- a/driver/tps544x28.c
+++ b/driver/tps544x28.c
@@ -94,7 +94,7 @@
  */
 static const u8 ocl_upper[] = { 4, 8, 11, 13, 16, 19, 31 };
 static const u8 ocl_amps[][7] = {
-	[TPS544628] = { 4, 5, 6, 7, 7, 7, 7 },
+	[TPS544628] = { 2, 4, 5, 6, 7, 7, 7 },
 	[TPS544A28] = { 4, 7, 10, 13, 13, 13, 13 },
 	[TPS544B28] = { 4, 7, 10, 13, 15, 18, 21 },
 };
@@ -486,7 +486,7 @@
 		i2c_smbus_read_byte_data(d->client, f->cmd);
 	if (ret < 0)
 		goto out;
-	word = (ret & f->writable & ~(f->mask << f->shift)) | (f->opts[i].code << f->shift);
+	word = (ret & ~(f->mask << f->shift)) | (f->opts[i].code << f->shift);
 	ret = f->word ? i2c_smbus_write_word_data(d->client, f->cmd, word) :
 		i2c_smbus_write_byte_data(d->client, f->cmd, word);
 out:
@@ -757,9 +757,12 @@
 	if (code < 0)
 		return code;
 	mutex_lock(&d->lock);
-	ret = i2c_smbus_write_word_data(d->client, TPS_OCL_CMD, code);
+	ret = i2c_smbus_read_word_data(d->client, TPS_OCL_CMD);
+	if (ret >= 0)
+		ret = i2c_smbus_write_word_data(d->client, TPS_OCL_CMD,
+						(ret & ~TPS_OCL_MASK) | code);
 	mutex_unlock(&d->lock);
-	return ret;
+	return ret < 0 ? ret : 0;
 }
 
 static const struct hwmon_ops tps_ops = {
@@ -792,7 +795,8 @@
 	if (ret < 0)
 		return ret;
 	if (ret != 4 || id[0] != 0x54 || id[2] != 0x28 || id[3] != 0)
-		return -ENODEV;
+		return dev_err_probe(&client->dev, -ENODEV,
+				     "unexpected MFR_MODEL %*ph\n", ret, id);
 	switch (id[1]) {
 	case 0x46:
 		name = "tps544628";
@@ -807,13 +811,15 @@
 		chip_id = TPS544B28;
 		break;
 	default:
-		return -ENODEV;
+		return dev_err_probe(&client->dev, -ENODEV,
+				     "unsupported MFR_MODEL %*ph\n", ret, id);
 	}
 	ret = i2c_smbus_read_byte_data(client, 0x20);
 	if (ret < 0)
 		return ret;
 	if (ret != 0x96)
-		return -EOPNOTSUPP;
+		return dev_err_probe(&client->dev, -ENODEV,
+				     "unexpected VOUT_MODE 0x%02x\n", ret);
 	d = devm_kzalloc(&client->dev, sizeof(*d), GFP_KERNEL);
 	if (!d)
 		return -ENOMEM;

        int ret;
 
-	if (r->wr != SEND)
+	if (r->wr != SEND && r->cmd != 0x21)
 		return -EOPNOTSUPP;
 	if (!capable(CAP_SYS_RAWIO))
 		return -EPERM;
@@ -192,6 +192,17 @@
 	ret = kstrtouint(buf, 16, &v);
 	if (ret)
 		return ret;
+	if (r->cmd == 0x21) {	/* VOUT_COMMAND: code window per VOUT_SCALE_LOOP */
+		static const u16 win[16][2] = { [8] = { 359, 922 }, [4] = { 512, 1844 },
+						[2] = { 1434, 3687 }, [1] = { 2868, 5632 } };
+		mutex_lock(&d->lock);
+		ret = i2c_smbus_read_word_data(d->client, 0x29);
+		if (ret >= 0)
+			ret = (!win[ret & 15][1] || v < win[ret & 15][0] || v > win[ret & 15][1]) ?
+			      -ERANGE : i2c_smbus_write_word_data(d->client, 0x21, v);
+		mutex_unlock(&d->lock);
+		return ret < 0 ? ret : count;
+	}
 	if (v != 1)
 		return -ERANGE;
 
