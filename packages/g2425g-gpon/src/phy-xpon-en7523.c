// SPDX-License-Identifier: GPL-2.0-only
/*
 * EN7523 xPON PHY backend, RECEIVE-ONLY.
 *
 * The frame (register names, provider set-up) is that of
 * drivers/phy/airoha/xpon/en7523.c by Matheus Sampaio Queiroga
 * <srherobrine20@gmail.com> in github.com/Sirherobrine23/airoha_kernel, branch
 * airoha_all, commit 83fc64e197ba81758c38054245335d4d81ea7816 (GPL-2.0-only).
 * The register sequence is not: it is the one the stock phy.ko of a GX Group
 * MT41P writes for GPON, taken with an emulator (tests/expected/en7523-phy.trace),
 * and tests/test_en7523.c compares them write by write. Left out on purpose:
 *  - the pin group "pon" (0x1fa20218 bit 0). It holds GPIO 16, the pin that
 *    keeps the laser off on the MT41P: gpon-rxmon refuses to run with it on;
 *  - the burst delimiter (0x404), which only shapes what is sent;
 *  - the 0x4110 step after PHY_READY, which lines up the transmit clock;
 *  - switching interrupts on: the core polls;
 *  - EPON: stock switches the laser on in its EPON set-up;
 *  - the 40 MHz crystal, which needs stock's calibration en7523_k_band().
 * Has run on an MT41P for 4 minutes, without a fibre (2026-12-28). Then the router
 * froze, see airoha_xpon_phy_read(). It has never received anything.
 */

#include <linux/bitfield.h>
#include <linux/debugfs.h>
#include <linux/delay.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/regmap.h>
#include <linux/seq_file.h>

#include "xpon.h"
#include "g2425g_rx_only.h"

/* Names in brackets are stock's, from the texts in its phy.ko. */
#define EN7523_REG_300C			0x300c
#define EN7523_TDC_SETTING		0x412c	/* (a_tdc_setting) */
#define  EN7523_TDC_SETTING_MASK	GENMASK(11, 8)
#define EN7523_NCPO_0			0x4130	/* (ncpo_online) */
#define EN7523_NCPO_1			0x4148
#define  EN7523_NCPO_GPON_25M		0x63886595	/* likely 2488.32 / 25 MHz, 8.24 bits */
#define EN7523_TDC_RESET		0x4134
#define EN7523_SERDES_CTRL2		0x4208
#define EN7523_REG_4600			0x4600

#define EN7523_TDCSET2			0x2

/*
 * 0x860 has the name GPIO_SSR in the stock kernel, so it is a register of the
 * pins (likely who shares them). Stock clears bit 10 there, and so do we where
 * it can be read. On the MT41P it gives 0xdeadbeef (seen 2026-12-28), as on the
 * EN7528, whose driver leaves it alone then: so do we.
 */
#define EN7523_SCU_GPIO_SSR		ECONET_SCU_PHY_CTRL0

/* chip SCU, only read */
#define EN7523_CHIP_SCU_STRAP		0x254
#define  EN7523_STRAP_XTAL_25M		BIT(19)	/* 0: 40 MHz */

/* Every offset is one that stock's phy.ko uses. */
static const u16 en7523_phy_regs[] = {
	0x104, 0x108, 0x124, 0x138, 0x1f8, 0x230, 0x234, 0x424,
	0x5f0, 0x5f4,
	0x408,	/* the transmitter's; the core only ever clears it, as stock does in O2 */
	0x300c, 0x3028, 0x4100, 0x4120, 0x4124, 0x412c, 0x4130, 0x4134,
	0x4148, 0x4200, 0x4204, 0x4208, 0x4214, 0x4248, 0x424c, 0x4344,
	0x4530, 0x4600, 0x4608, 0x4804, 0x4808,
};

static const u16 en7523_phy_ro_regs[] = {
	0x130, 0x21c, 0x238, 0x23c, 0x240, 0x244, 0x248, 0x24c,
	0x250, 0x254, 0x258, 0x298, 0x5e0, 0x5f8, 0x4800,
	/* the transmitter's: burst framing, counters, burst enable */
	0x400, 0x404, 0x40c, 0x434, 0x438, 0x4244,
};

/* Stock Mode_Config_7523(1). */
static int en7523_mode_config(struct airoha_xpon_phy *priv)
{
	u32 inv = priv->trans_invert;
	int ret;

	/* the analog part has its own copies of two bits of XPON_SETTING */
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL0, BIT(29),
			    inv & XPON_SETTING_RX_SD_INV ? BIT(29) : 0);
	airoha_xpon_phy_rmw(priv, XPON_SERDES_CTRL0, BIT(24),
			    inv & XPON_SETTING_BURST_EN_INV ? BIT(24) : 0);

	ret = regmap_update_bits(priv->scu, EN7523_SCU_WAN_CONF,
				 EN7523_SCU_WAN_MODE_MASK, EN7523_SCU_WAN_MODE_GPON);
	if (ret)
		return ret;
	udelay(1);

	airoha_xpon_phy_rmw(priv, EN7523_TDC_SETTING, BIT(0), BIT(0));
	airoha_xpon_phy_rmw(priv, XPON_PHYSET10, XPON_PHYSET10_GPON, XPON_PHYSET10_GPON);
	udelay(1);

	airoha_xpon_phy_write(priv, EN7523_REG_300C, 0x00fd0280);
	airoha_xpon_phy_write(priv, EN7523_REG_4600, 0x11c42012);
	airoha_xpon_phy_write(priv, XPON_FREQ_CTRL, 0x54101801);
	airoha_xpon_phy_write(priv, XPON_CDR_CTRL, 0x00380013);
	airoha_xpon_phy_write(priv, EN7523_NCPO_0, EN7523_NCPO_GPON_25M);
	airoha_xpon_phy_write(priv, EN7523_NCPO_1, EN7523_NCPO_GPON_25M);
	airoha_xpon_phy_rmw(priv, XPON_SERDES_CTRL19, GENMASK(15, 0), 0x0b02);
	airoha_xpon_phy_rmw(priv, EN7523_TDC_SETTING, EN7523_TDC_SETTING_MASK,
			    FIELD_PREP(EN7523_TDC_SETTING_MASK, EN7523_TDCSET2));
	airoha_xpon_phy_rmw(priv, EN7523_SERDES_CTRL2, BIT(8), 0);
	airoha_xpon_phy_write(priv, XPON_RX_CTRL0, 0x18001722);
	airoha_xpon_phy_rmw(priv, XPON_SERDES_CTRL5, GENMASK(31, 16), 0x03f00000);
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL13, BIT(0), BIT(0));
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL12, BIT(16), BIT(16));
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL0, BIT(28), 0);
	airoha_xpon_phy_write(priv, XPON_SERDES_CTRL18, 0x00000002);
	/* stock switches the pin group "pon" on here */
	airoha_xpon_phy_rmw(priv, XPON_SERDES_CTRL0, BIT(0), BIT(0));

	airoha_xpon_phy_rmw(priv, EN7523_TDC_RESET, BIT(28), BIT(28));
	udelay(1);
	airoha_xpon_phy_rmw(priv, EN7523_TDC_RESET, BIT(28), 0);
	mdelay(2);
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL0, BIT(28), BIT(28));
	mdelay(1);
	airoha_xpon_phy_rmw(priv, XPON_PMA_CTRL0, BIT(30), BIT(30));
	airoha_xpon_phy_rmw(priv, XPON_RX_MODE_CTRL, GENMASK(2, 0), 1);

	airoha_xpon_phy_rmw(priv, XPON_SERDES_RESET, XPON_SERDES_RESET_RX | XPON_SERDES_RESET_CDR,
			    XPON_SERDES_RESET_RX | XPON_SERDES_RESET_CDR);
	udelay(1);
	airoha_xpon_phy_rmw(priv, XPON_SERDES_RESET, XPON_SERDES_RESET_RX, 0);
	udelay(1);
	return 0;
}

/*
 * Fails on what a dead register gives: that must never be written back. The one
 * that is not there may say so, see EN7523_SCU_GPIO_SSR: the caller looks.
 */
static int en7523_scu_read(struct airoha_xpon_phy *priv, u32 reg, u32 *val)
{
	int ret = regmap_read(priv->scu, reg, val);

	if (!ret && ((*val == 0xdeadbeef && reg != EN7523_SCU_GPIO_SSR) || *val == ~0U))
		ret = dev_err_probe(priv->dev, -EIO, "SCU %#x reads %#x: refusing\n", reg, *val);
	return ret;
}

/*
 * What stock does between the PHY reset and phy_fw_ready(1): the end of
 * pon_phy_scu_reset_init(), with the mode set before and once more after it.
 */
static int en7523_configure(struct airoha_xpon_phy *priv)
{
	u32 val, ssr;
	int ret;

	if (priv->submode != AIROHA_XPON_PHY_SUBMODE_GPON)
		return dev_err_probe(priv->dev, -EOPNOTSUPP, "only GPON is supported\n");

	/* before anything is written */
	ret = en7523_scu_read(priv, ECONET_SCU_PHY_CTRL1, &val);
	ret = ret ?: en7523_scu_read(priv, EN7523_SCU_GPIO_SSR, &ssr);
	if (ret)
		return ret;

	/* the core puts it back at power-off */
	if (!priv->wan_conf_saved &&
	    !regmap_read(priv->scu, EN7523_SCU_WAN_CONF, &priv->wan_conf))
		priv->wan_conf_saved = true;

	airoha_xpon_phy_rmw(priv, XPON_PHYFWREADY, XPON_PHYFWREADY_READY, 0);
	ret = en7523_mode_config(priv);
	if (ret)
		return ret;

	airoha_xpon_phy_pulse_rx(priv);
	airoha_xpon_phy_rmw(priv, XPON_PHYSET3, BIT(2), 0);

	ret = en7523_scu_read(priv, ECONET_SCU_PHY_CTRL1, &val);
	ret = ret ?: regmap_write(priv->scu, ECONET_SCU_PHY_CTRL1, val & ~ECONET_SCU_PHY_CTRL1_DIS);
	ret = ret ?: en7523_scu_read(priv, EN7523_SCU_GPIO_SSR, &val);
	/* once not there, never written */
	if (!ret && (ssr == 0xdeadbeef || val == 0xdeadbeef))
		dev_info(priv->dev, "SCU 0x860 reads 0xdeadbeef: not touched\n");
	else
		ret = ret ?: regmap_write(priv->scu, EN7523_SCU_GPIO_SSR,
					  val & ~ECONET_SCU_PHY_CTRL0_DIS);
	if (ret)
		return ret;

	econet_xpon_phy_counter_init(priv);
	econet_xpon_phy_counter_clear(priv, ECONET_XPON_COUNTER_CLEAR_ALL &
				      ~ECONET_XPON_COUNTER_CLEAR_RX3);
	airoha_xpon_phy_write(priv, XPON_TDCSET2, EN7523_TDCSET2);
	airoha_xpon_phy_write(priv, XPON_SETTING,
			      (ECONET_XPON_SETTING_EN757X & ~XPON_SETTING_INV_MASK) |
			      priv->trans_invert);

	ret = en7523_mode_config(priv);
	if (ret)
		return ret;

	airoha_xpon_phy_rmw(priv, XPON_PHYFWREADY, XPON_PHYFWREADY_READY,
			    XPON_PHYFWREADY_READY);

	/* as xpon_phy_start(), but no interrupt is switched on */
	airoha_xpon_phy_write(priv, XPON_INT_STATUS_CLR, 0xff);
	airoha_xpon_phy_write(priv, XPON_PMA_INT_STATUS_CLR, 0xfe);
	airoha_xpon_phy_rmw(priv, XPON_INT_ENABLE, GENMASK(7, 0), 0);
	airoha_xpon_phy_rmw(priv, XPON_PMA_INT_ENABLE, GENMASK(7, 0), 0);
	return 0;
}

/*
 * /sys/kernel/debug/en7523-xpon-phy: ready, state, setting, signal, the counters for
 * what is sent (on, frames, bursts), burst enable. For whoever wants to look: a
 * register that is read round this driver can meet a reset, and hang the bus.
 */
static int en7523_regs_show(struct seq_file *s, void *unused)
{
	static const u16 regs[] = { 0x104, 0x130, 0x138, 0x5e0, 0x424, 0x434, 0x438, 0x4244 };
	struct airoha_xpon_phy *priv = s->private;
	u32 base = platform_get_resource(to_platform_device(priv->dev), IORESOURCE_MEM, 0)->start;
	int i;

	if (!READ_ONCE(priv->powered)) {
		seq_puts(s, "off\n");
		return 0;
	}
	for (i = 0; i < ARRAY_SIZE(regs); i++)
		seq_printf(s, "0x%08x=0x%08x\n", base + regs[i], airoha_xpon_phy_read(priv, regs[i]));
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(en7523_regs);

/* waits for whoever is reading it, before priv goes */
static void en7523_remove_file(void *file)
{
	debugfs_remove(file);
}

static int en7523_probe(struct airoha_xpon_phy *priv, struct platform_device *pdev)
{
	struct resource *res = platform_get_resource_byname(pdev, IORESOURCE_MEM, "chip-scu");
	void __iomem *chip_scu;

	if (!res)
		return dev_err_probe(priv->dev, -EINVAL, "missing \"chip-scu\" reg entry\n");
	/* it belongs to the clock driver: map it, do not claim it */
	chip_scu = devm_ioremap(priv->dev, res->start, resource_size(res));
	if (!chip_scu)
		return -ENOMEM;
	if (!(readl(chip_scu + EN7523_CHIP_SCU_STRAP) & EN7523_STRAP_XTAL_25M))
		return dev_err_probe(priv->dev, -EOPNOTSUPP,
				     "40 MHz crystal: its set-up is not written\n");
	return devm_add_action_or_reset(priv->dev, en7523_remove_file,
					debugfs_create_file("en7523-xpon-phy", 0400, NULL, priv,
							    &en7523_regs_fops));
}

static const struct airoha_xpon_phy_soc_data en7523_xpon_phy_data = {
	.name = "EN7523",
	.min_size = 0x4814,
	.has_integrated_pma = true,
	.manages_fw_ready = true,
	.regs = en7523_phy_regs,
	.num_regs = ARRAY_SIZE(en7523_phy_regs),
	.ro_regs = en7523_phy_ro_regs,
	.num_ro_regs = ARRAY_SIZE(en7523_phy_ro_regs),
	.consumer_retries = true,
	.probe = en7523_probe,
	.configure = en7523_configure,
};

static const struct of_device_id en7523_xpon_phy_of_match[] = {
	{ .compatible = "airoha,en7523-xpon-phy", .data = &en7523_xpon_phy_data },
	{ }
};
MODULE_DEVICE_TABLE(of, en7523_xpon_phy_of_match);

static struct platform_driver en7523_xpon_phy_driver = {
	.probe = airoha_xpon_phy_probe,
	.shutdown = airoha_xpon_phy_shutdown,
	.driver = {
		.name = "airoha-en7523-xpon-phy",
		.of_match_table = en7523_xpon_phy_of_match,
	},
};
module_platform_driver(en7523_xpon_phy_driver);

MODULE_DESCRIPTION("Airoha EN7523 xPON PHY driver, receive-only");
MODULE_VERSION(G2425G_GPON_VERSION);
MODULE_AUTHOR("Matheus Sampaio Queiroga <srherobrine20@gmail.com>");
MODULE_LICENSE("GPL");
