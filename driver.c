// SPDX-License-Identifier: GPL-2.0+
/*
 * Hardware monitoring driver for TI TPS546B25 buck converter
 */

#include <linux/bitops.h>
#include <linux/device.h>
#include <linux/err.h>
#include <linux/i2c.h>
#include <linux/kernel.h>
#include <linux/kstrtox.h>
#include <linux/math.h>
#include <linux/minmax.h>
#include <linux/module.h>
#include <linux/pmbus.h>
#include <linux/sysfs.h>
#include <linux/version.h>
#include "pmbus.h"

/* Read-only: relative limits, linear, exponent -9 */
#define TPS546B25_VOUT_MODE		0x97
#define TPS546B25_VOUT_MODE_RELATIVE	BIT(7)
#define TPS546B25_VOUT_ONE		512	/* 1.0 at exponent -9 */

#define TPS546B25_VOUT_MIN		0x2b

/*
 * VOUT_MODE cannot be switched to absolute, and the PMBus core rejects
 * relative mode. Report absolute mode and convert the VOUT limits below.
 */
static int tps546b25_read_byte_data(struct i2c_client *client, int page, int reg)
{
	if (reg == PMBUS_VOUT_MODE)
		return TPS546B25_VOUT_MODE & ~TPS546B25_VOUT_MODE_RELATIVE;

	return -ENODATA;
}

static int tps546b25_read_word_data(struct i2c_client *client, int page,
				    int phase, int reg)
{
	int limit, vout;

	switch (reg) {
	case PMBUS_VOUT_OV_FAULT_LIMIT:
	case PMBUS_VOUT_OV_WARN_LIMIT:
	case PMBUS_VOUT_UV_WARN_LIMIT:
	case PMBUS_VOUT_UV_FAULT_LIMIT:
		break;
	default:
		return -ENODATA;
	}

	limit = pmbus_read_word_data(client, page, phase, reg);
	if (limit < 0)
		return limit;

	vout = pmbus_read_word_data(client, page, phase, PMBUS_VOUT_COMMAND);
	if (vout < 0)
		return vout;

	return min_t(u32, DIV_ROUND_CLOSEST((u32)limit * vout, TPS546B25_VOUT_ONE),
		     U16_MAX);
}

/* Absolute voltage -> ratio of VOUT_COMMAND */
static int tps546b25_write_vout_limit(struct i2c_client *client, int page,
				      int reg, u16 word, int max)
{
	int vout, ratio;

	vout = pmbus_read_word_data(client, page, 0xff, PMBUS_VOUT_COMMAND);
	if (vout < 0)
		return vout;
	if (!vout)
		return -EINVAL;

	ratio = DIV_ROUND_CLOSEST(word * TPS546B25_VOUT_ONE, vout);

	return pmbus_write_word_data(client, page, reg, min(ratio, max));
}

/*
 * The LINEAR11 limits have a read-only exponent, and the chip NACKs writes
 * which try to change it. Re-encode the value using the chip's exponent.
 */
static int tps546b25_write_linear11(struct i2c_client *client, int page,
				    int reg, u16 word, int max)
{
	int cur, mantissa, shift;

	cur = pmbus_read_word_data(client, page, 0xff, reg);
	if (cur < 0)
		return cur;

	mantissa = max(sign_extend32(word, 10), 0);
	shift = sign_extend32(word >> 11, 4) - sign_extend32(cur >> 11, 4);
	if (shift > 0)
		mantissa <<= min(shift, 16);
	else if (shift < 0)
		mantissa = (mantissa + (1 << (-shift - 1))) >> -shift;

	return pmbus_write_word_data(client, page, reg,
				     (cur & 0xf800) | min(mantissa, max));
}

static int tps546b25_write_word_data(struct i2c_client *client, int page,
				     int reg, u16 word)
{
	switch (reg) {
	case PMBUS_VOUT_OV_FAULT_LIMIT:
	case PMBUS_VOUT_OV_WARN_LIMIT:
		return tps546b25_write_vout_limit(client, page, reg, word, 0x7ff);
	case PMBUS_VOUT_UV_WARN_LIMIT:
	case PMBUS_VOUT_UV_FAULT_LIMIT:
		return tps546b25_write_vout_limit(client, page, reg, word, 0x3ff);
	case PMBUS_IOUT_OC_FAULT_LIMIT:
		/* Bits 7:6 are only writable when stacked, NACKed otherwise */
		return tps546b25_write_linear11(client, page, reg, word, 0xff);
	case PMBUS_IOUT_OC_WARN_LIMIT:
	case PMBUS_OT_FAULT_LIMIT:
	case PMBUS_OT_WARN_LIMIT:
		return tps546b25_write_linear11(client, page, reg, word, 0x3f);
	case PMBUS_VIN_OV_FAULT_LIMIT:
		return tps546b25_write_linear11(client, page, reg, word, 0x0f);
	default:
		return -ENODATA;
	}
}

static ssize_t vout_command_show(struct device *dev,
				 struct device_attribute *attr, char *buf)
{
	struct i2c_client *client = to_i2c_client(dev->parent);
	int ret;

	ret = pmbus_lock_interruptible(client);
	if (ret)
		return ret;

	ret = pmbus_read_word_data(client, 0, 0xff, PMBUS_VOUT_COMMAND);
	pmbus_unlock(client);
	if (ret < 0)
		return ret;

	return sysfs_emit(buf, "0x%04x\n", ret);
}

static ssize_t vout_command_store(struct device *dev,
				  struct device_attribute *attr,
				  const char *buf, size_t count)
{
	struct i2c_client *client = to_i2c_client(dev->parent);
	int ret, min, max;
	u16 word;

	ret = kstrtou16(buf, 0, &word);
	if (ret)
		return ret;

	ret = pmbus_lock_interruptible(client);
	if (ret)
		return ret;

	min = pmbus_read_word_data(client, 0, 0xff, TPS546B25_VOUT_MIN);
	if (min < 0) {
		ret = min;
		goto unlock;
	}

	max = pmbus_read_word_data(client, 0, 0xff, PMBUS_VOUT_MAX);
	if (max < 0) {
		ret = max;
		goto unlock;
	}

	/* The chip clamps instead of failing the write, so refuse it here */
	if (word < min || word > max) {
		ret = -ERANGE;
		goto unlock;
	}

	ret = pmbus_write_word_data(client, 0, PMBUS_VOUT_COMMAND, word);

unlock:
	pmbus_unlock(client);

	return ret < 0 ? ret : count;
}
static DEVICE_ATTR_RW(vout_command);

static struct attribute *tps546b25_attrs[] = {
	&dev_attr_vout_command.attr,
	NULL
};
ATTRIBUTE_GROUPS(tps546b25);

static struct pmbus_driver_info tps546b25_info = {
	.pages = 1,
	.format[PSC_VOLTAGE_IN] = linear,
	.format[PSC_VOLTAGE_OUT] = linear,
	.format[PSC_CURRENT_OUT] = linear,
	.format[PSC_TEMPERATURE] = linear,
	.func[0] = PMBUS_HAVE_VIN | PMBUS_HAVE_STATUS_INPUT
			| PMBUS_HAVE_VOUT | PMBUS_HAVE_STATUS_VOUT
			| PMBUS_HAVE_IOUT | PMBUS_HAVE_STATUS_IOUT
			| PMBUS_HAVE_TEMP | PMBUS_HAVE_STATUS_TEMP,
	.read_byte_data = tps546b25_read_byte_data,
	.read_word_data = tps546b25_read_word_data,
	.write_word_data = tps546b25_write_word_data,
	.groups = tps546b25_groups,
};

static int tps546b25_probe(struct i2c_client *client)
{
	int reg, ret;

	reg = i2c_smbus_read_byte_data(client, PMBUS_VOUT_MODE);
	if (reg < 0)
		return reg;

	if (reg != TPS546B25_VOUT_MODE)
		return dev_err_probe(&client->dev, -ENODEV,
				     "unexpected VOUT_MODE 0x%02x\n", reg);

	ret = pmbus_do_probe(client, &tps546b25_info);
	if (ret)
		return ret;

	/* These follow VOUT_COMMAND, which can change at any time */
	pmbus_set_update(client, PMBUS_VOUT_OV_FAULT_LIMIT, true);
	pmbus_set_update(client, PMBUS_VOUT_OV_WARN_LIMIT, true);
	pmbus_set_update(client, PMBUS_VOUT_UV_WARN_LIMIT, true);
	pmbus_set_update(client, PMBUS_VOUT_UV_FAULT_LIMIT, true);

	return 0;
}

static const struct i2c_device_id tps546b25_id[] = {
	{ .name = "tps546b25" },
	{ }
};
MODULE_DEVICE_TABLE(i2c, tps546b25_id);

static const struct of_device_id __maybe_unused tps546b25_of_match[] = {
	{ .compatible = "ti,tps546b25" },
	{ }
};
MODULE_DEVICE_TABLE(of, tps546b25_of_match);

static struct i2c_driver tps546b25_driver = {
	.driver = {
		.name = "tps546b25",
		.of_match_table = of_match_ptr(tps546b25_of_match),
	},
	.probe = tps546b25_probe,
	.id_table = tps546b25_id,
};

module_i2c_driver(tps546b25_driver);

MODULE_AUTHOR("Your Name <you@example.com>");
MODULE_DESCRIPTION("PMBus driver for TI TPS546B25");
MODULE_LICENSE("GPL");
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
MODULE_IMPORT_NS("PMBUS");
#else
MODULE_IMPORT_NS(PMBUS);
#endif
