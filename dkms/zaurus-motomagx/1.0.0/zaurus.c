// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Copyright (C) 2002 Pavel Machek <pavel@ucw.cz>
 * Copyright (C) 2002-2005 by David Brownell
 */

// #define	DEBUG			// error path messages, extra info
// #define	VERBOSE			// more; success messages

#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/ethtool.h>
#include <linux/workqueue.h>
#include <linux/mii.h>
#include <linux/crc32.h>
#include <linux/usb.h>
#include <linux/usb/cdc.h>
#include <linux/usb/usbnet.h>
#include <linux/inet.h>


/*
 * All known Zaurii lie about their standards conformance.  At least
 * the earliest SA-1100 models lie by saying they support CDC Ethernet.
 * Some later models (especially PXA-25x and PXA-27x based ones) lie
 * and say they support CDC MDLM (for access to cell phone modems).
 *
 * There are non-Zaurus products that use these same protocols too.
 *
 * The annoying thing is that at the same time Sharp was developing
 * that annoying standards-breaking software, the Linux community had
 * a simple "CDC Subset" working reliably on the same SA-1100 hardware.
 * That is, the same functionality but not violating standards.
 *
 * The CDC Ethernet nonconformance points are troublesome to hosts
 * with a true CDC Ethernet implementation:
 *   - Framing appends a CRC, which the spec says drivers "must not" do;
 *   - Transfers data in altsetting zero, instead of altsetting 1;
 *   - All these peripherals use the same ethernet address.
 *
 * The CDC MDLM nonconformance is less immediately troublesome, since all
 * MDLM implementations are quasi-proprietary anyway.
 */

/* =========================================================================
 * Belcarra Vendor Request - configure device-side IP via USB control transfer
 *
 * MOTOMAGX phones use Belcarra USB LAN (BLAN) protocol. The device-side
 * IP address is NOT hardcoded; it must be set by the host via Vendor
 * Requests before the network can function.
 *
 * Vendor Request format (Host-to-Device, Vendor type, Device recipient):
 *   bRequest = BELCARRA_SETIP     (0x05): 4 bytes device IP address
 *   bRequest = BELCARRA_SETMSK    (0x06): 4 bytes subnet mask
 *   bRequest = BELCARRA_SETROUTER (0x07): 4 bytes gateway IP
 *   bRequest = BELCARRA_PING     (0x09): 0 bytes, triggers config apply
 *
 * After SETIP + SETMSK + SETROUTER are all set, PING triggers the device
 * kernel to call net_os_config() -> config_bh() -> network_attach(), which
 * configures the usbl0 interface and brings it UP.
 * ========================================================================= */

#define BELCARRA_SETIP		0x05
#define BELCARRA_SETMSK		0x06
#define BELCARRA_SETROUTER	0x07
#define BELCARRA_PING		0x09

/* Default IP configuration for MOTOMAGX phones */
#define MOTOMAGX_DEVICE_IP	"192.168.16.2"
#define MOTOMAGX_HOST_IP	"192.168.16.1"
#define MOTOMAGX_SUBNET_MASK	"255.255.255.248"

/* Module parameters for device-side IP configuration.
 * Use 0444 (read-only) because changing these at runtime would not
 * re-send Vendor Requests to the already-bound device.
 */
static char *device_ip = MOTOMAGX_DEVICE_IP;
module_param(device_ip, charp, 0444);
MODULE_PARM_DESC(device_ip,
	"Device-side IP address to set via Belcarra Vendor Request "
	"(default: " MOTOMAGX_DEVICE_IP ")");

static char *host_ip = MOTOMAGX_HOST_IP;
module_param(host_ip, charp, 0444);
MODULE_PARM_DESC(host_ip,
	"Host-side gateway IP to send via Belcarra Vendor Request "
	"(default: " MOTOMAGX_HOST_IP ")");

static char *subnet_mask = MOTOMAGX_SUBNET_MASK;
module_param(subnet_mask, charp, 0444);
MODULE_PARM_DESC(subnet_mask,
	"Subnet mask to send via Belcarra Vendor Request "
	"(default: " MOTOMAGX_SUBNET_MASK ")");

/*
 * Send a Belcarra Vendor Request to the USB device, with retry.
 * IP addresses are encoded in wValue (high 16 bits) and wIndex (low 16 bits),
 * with no data phase (wLength=0).
 * bRequestType = USB_DIR_OUT | USB_TYPE_VENDOR | USB_RECIP_DEVICE (0x40).
 * Returns 0 on success, negative errno on failure.
 *
 * The device Gadget driver may not be fully ready immediately after
 * USB enumeration, so we retry on STALL (EPIPE) a few times.
 */
#define BELCARRA_RETRIES	5
#define BELCARRA_RETRY_DELAY_MS	200

static int belcarra_vendor_request(struct usbnet *dev,
		u8 request, u16 wValue, u16 wIndex)
{
	int ret, i;

	for (i = 0; i < BELCARRA_RETRIES; i++) {
		ret = usb_control_msg(dev->udev, usb_sndctrlpipe(dev->udev, 0),
			request,
			USB_DIR_OUT | USB_TYPE_VENDOR | USB_RECIP_DEVICE,
			wValue, wIndex,
			NULL, 0,
			USB_CTRL_SET_TIMEOUT);
		if (ret >= 0)
			return ret;
		/* Retry on STALL (EPIPE) — device may not be ready yet */
		if (ret == -EPIPE && i < BELCARRA_RETRIES - 1) {
			dev_dbg(&dev->udev->dev,
				"Belcarra request 0x%02x STALL, retry %d/%d\n",
				request, i + 1, BELCARRA_RETRIES);
			msleep(BELCARRA_RETRY_DELAY_MS);
			continue;
		}
		break;
	}
	return ret;
}

/*
 * Encode an IP address string into wValue + wIndex.
 * "A.B.C.D" -> wValue = (A << 8) | B, wIndex = (C << 8) | D
 * This matches the Belcarra protocol format discovered via probing.
 *
 * in_aton() returns the IP in network byte order (__be32).
 * We must convert to host byte order before extracting bytes.
 */
static void belcarra_encode_ip(const char *ip_str, u16 *wValue, u16 *wIndex)
{
	u32 addr = be32_to_cpu(in_aton(ip_str));
	u8 a = (addr >> 24) & 0xFF;
	u8 b = (addr >> 16) & 0xFF;
	u8 c = (addr >> 8) & 0xFF;
	u8 d = addr & 0xFF;
	/* 
	 * The Motorola device kernel (net-fd.c) decodes the IP as follows:
	 *   ip_addr = ntohl((request->wValue << 16) | request->wIndex);
	 * For 192.168.16.2, host byte order is 0xC0A81002.
	 * Since ntohl byte-swaps on LE, we need the combined value to be 0x0210A8C0.
	 * Thus, wValue = 0x0210 and wIndex = 0xA8C0.
	 */
	*wValue = (d << 8) | c;
	*wIndex = (b << 8) | a;
}

/*
 * Validate a dotted-quad IPv4 parameter strictly (0..255 per octet).
 * Returns true only for well-formed addresses like "192.168.16.2".
 * This protects against silently misconfiguring the device when a
 * module parameter is mistyped (e.g. "192.167.16.2").
 */
static bool belcarra_ip_valid(const char *ip)
{
	u8 octets[4];

	/* in4_pton(): kernel strict dotted-quad parser, returns false on garbage */
	return in4_pton(ip, -1, octets, '\0', NULL);
}

/* How many times the whole Belcarra sequence may be attempted. */
#define BELCARRA_MAX_ROUNDS	3

/*
 * One complete Belcarra round: SETIP + SETMSK + SETROUTER + PING.
 * The device kernel (net-fd.c) requires the three SET* values all set,
 * then PING to trigger network_attach().
 *
 * Returns 0 when every request succeeded, otherwise the first negative
 * errno. Callers treat -ENODEV/-ESHUTDOWN/-EPROTO as "device is gone"
 * (hotplug race / unplug mid-sequence) and stop issuing traffic.
 */
static int belcarra_round(struct usbnet *dev)
{
	u16 wval, wind;
	int ret;

	/* SETIP: device-side IP address */
	belcarra_encode_ip(device_ip, &wval, &wind);
	ret = belcarra_vendor_request(dev, BELCARRA_SETIP, wval, wind);
	if (ret < 0) {
		dev_warn(&dev->udev->dev, "Belcarra SETIP failed: %d\n", ret);
		return ret;
	}
	dev_info(&dev->udev->dev, "Belcarra SETIP ok (ret=%d): %s\n", ret, device_ip);

	/* SETMSK: subnet mask */
	belcarra_encode_ip(subnet_mask, &wval, &wind);
	ret = belcarra_vendor_request(dev, BELCARRA_SETMSK, wval, wind);
	if (ret < 0) {
		dev_warn(&dev->udev->dev, "Belcarra SETMSK failed: %d\n", ret);
		return ret;
	}
	dev_info(&dev->udev->dev, "Belcarra SETMSK ok (ret=%d): %s\n", ret, subnet_mask);

	/* SETROUTER: host IP address */
	belcarra_encode_ip(host_ip, &wval, &wind);
	ret = belcarra_vendor_request(dev, BELCARRA_SETROUTER, wval, wind);
	if (ret < 0) {
		dev_warn(&dev->udev->dev, "Belcarra SETROUTER failed: %d\n", ret);
		return ret;
	}
	dev_info(&dev->udev->dev, "Belcarra SETROUTER ok (ret=%d): %s\n", ret, host_ip);

	/* PING: trigger device to apply configuration.
	 * Failure here is not fatal (logged only): on MOTOMAGX the config is
	 * applied by the three SET* requests themselves when NETWORK_CONFIGURED
	 * is set; on EZX (6027) touchpoints come from the final round's PING. */
	ret = belcarra_vendor_request(dev, BELCARRA_PING, 0, 0);
	if (ret < 0)
		dev_warn(&dev->udev->dev, "Belcarra PING failed: %d\n", ret);
	else
		dev_info(&dev->udev->dev, "Belcarra PING ok (ret=%d)\n", ret);

	return 0;
}

/*
 * Configure device-side IP via Belcarra Vendor Requests.
 * Called asynchronously via delayed_work for MOTOMAGX devices.
 * Protocol: bRequestType=0x40 (VENDOR|DEVICE), IP in wValue+wIndex, no data phase.
 *
 * Retry policy:
 *   - per-request: BELCARRA_RETRIES on STALL (gadget warm-up), see above;
 *   - per-sequence: up to BELCARRA_MAX_ROUNDS full rounds.
 *
 * IMPORTANT: on many Motorola devices, requests arriving before the device
 * is fully configured are silently IGNORED (not STALLed!) and never trigger
 * net_os_config(). Losing a round must therefore NEVER abort the sequence —
 * a later delayed round is the only thing that recovers it. (Before this
 * fix, the code returned early on first-round failure, killing the recovery
 * pass exactly when it was needed.)
 *
 * On EZX (6027) devices, the final round's PING ultimately triggers
 * notification_schedule_bh() -> hotplug_bh() -> hotplug_attach(), whose
 * userspace hotplug script applies the stored IP on the phone's usbl0.
 *
 * The sequence stops early ONLY when the device has physically gone away.
 */
static void belcarra_configure_device(struct usbnet *dev)
{
	int round, ret = 0;

	/* Allow device-side Gadget driver time to initialize after bind.
	 * The device kernel (net-fd.c) needs its OTG function driver
	 * fully set up before it can handle Vendor Requests.
	 */
	msleep(500);

	for (round = 1; round <= BELCARRA_MAX_ROUNDS; round++) {
		ret = belcarra_round(dev);

		/* Device disconnected underneath us: stop touching it. */
		if (ret == -ENODEV || ret == -ESHUTDOWN || ret == -EPROTO)
			return;

		if (ret == 0)
			break;

		/* Give the device-side state machine time to settle, then retry
		 * the full sequence (not just one request). */
		if (round < BELCARRA_MAX_ROUNDS)
			msleep(1500);
	}

	if (ret == 0) {
		dev_info(&dev->udev->dev,
			 "Belcarra: device IP %s, mask %s, gateway %s configured (round %d)\n",
			 device_ip, subnet_mask, host_ip, round);
	} else {
		dev_warn(&dev->udev->dev,
			 "Belcarra: config still incomplete after %d rounds\n",
			 BELCARRA_MAX_ROUNDS);
	}
}

struct motomagx_config_work {
	struct delayed_work dwork;
	struct usbnet *dev;
};

static void motomagx_config_work_func(struct work_struct *work)
{
	struct motomagx_config_work *mw = container_of(work, struct motomagx_config_work, dwork.work);
	belcarra_configure_device(mw->dev);
}

static struct sk_buff *
zaurus_tx_fixup(struct usbnet *dev, struct sk_buff *skb, gfp_t flags)
{
	int			padlen;
	struct sk_buff		*skb2;

	padlen = 2;
	if (!skb_cloned(skb)) {
		int	tailroom = skb_tailroom(skb);
		if ((padlen + 4) <= tailroom)
			goto done;
	}
	skb2 = skb_copy_expand(skb, 0, 4 + padlen, flags);
	dev_kfree_skb_any(skb);
	skb = skb2;
	if (skb) {
		u32		fcs;
done:
		fcs = crc32_le(~0, skb->data, skb->len);
		fcs = ~fcs;

		skb_put_u8(skb, fcs & 0xff);
		skb_put_u8(skb, (fcs >> 8) & 0xff);
		skb_put_u8(skb, (fcs >> 16) & 0xff);
		skb_put_u8(skb, (fcs >> 24) & 0xff);
	}
	return skb;
}

static int zaurus_bind(struct usbnet *dev, struct usb_interface *intf)
{
	/* Belcarra's funky framing has other options; mostly
	 * TRAILERS (!) with 4 bytes CRC, and maybe 2 pad bytes.
	 */
	dev->net->hard_header_len += 6;
	dev->rx_urb_size = dev->net->hard_header_len + dev->net->mtu;
	return usbnet_generic_cdc_bind(dev, intf);
}

/* PDA style devices are always connected if present */
static int always_connected (struct usbnet *dev)
{
	return 0;
}

static const struct driver_info	zaurus_sl5x00_info = {
	.description =	"Sharp Zaurus SL-5x00",
	.flags =	FLAG_POINTTOPOINT | FLAG_FRAMING_Z,
	.check_connect = always_connected,
	.bind =		zaurus_bind,
	.unbind =	usbnet_cdc_unbind,
	.tx_fixup =	zaurus_tx_fixup,
};
#define	ZAURUS_STRONGARM_INFO	((unsigned long)&zaurus_sl5x00_info)

static const struct driver_info	zaurus_pxa_info = {
	.description =	"Sharp Zaurus, PXA-2xx based",
	.flags =	FLAG_POINTTOPOINT | FLAG_FRAMING_Z,
	.check_connect = always_connected,
	.bind =		zaurus_bind,
	.unbind =	usbnet_cdc_unbind,
	.tx_fixup =	zaurus_tx_fixup,
};
#define	ZAURUS_PXA_INFO		((unsigned long)&zaurus_pxa_info)

static const struct driver_info	olympus_mxl_info = {
	.description =	"Olympus R1000",
	.flags =	FLAG_POINTTOPOINT | FLAG_FRAMING_Z,
	.check_connect = always_connected,
	.bind =		zaurus_bind,
	.unbind =	usbnet_cdc_unbind,
	.tx_fixup =	zaurus_tx_fixup,
};
#define	OLYMPUS_MXL_INFO	((unsigned long)&olympus_mxl_info)


/* Some more recent products using Lineo/Belcarra code will wrongly claim
 * CDC MDLM conformance.  They aren't conformant:  data endpoints live
 * in the control interface, there's no data interface, and it's not used
 * to talk to a cell phone radio.  But at least we can detect these two
 * pseudo-classes, rather than growing this product list with entries for
 * each new nonconformant product (sigh).
 */
static const u8 safe_guid[16] = {
	0x5d, 0x34, 0xcf, 0x66, 0x11, 0x18, 0x11, 0xd6,
	0xa2, 0x1a, 0x00, 0x01, 0x02, 0xca, 0x9a, 0x7f,
};
static const u8 blan_guid[16] = {
	0x74, 0xf0, 0x3d, 0xbd, 0x1e, 0xc1, 0x44, 0x70,
	0xa3, 0x67, 0x71, 0x34, 0xc9, 0xf5, 0x54, 0x37,
};

static int blan_mdlm_bind(struct usbnet *dev, struct usb_interface *intf)
{
	u8				*buf = intf->cur_altsetting->extra;
	int				len = intf->cur_altsetting->extralen;
	struct usb_cdc_mdlm_desc	*desc = NULL;
	struct usb_cdc_mdlm_detail_desc	*detail = NULL;

	while (len > 3) {
		if (buf [1] != USB_DT_CS_INTERFACE)
			goto next_desc;

		/* use bDescriptorSubType, and just verify that we get a
		 * "BLAN" (or "SAFE") descriptor.
		 */
		switch (buf [2]) {
		case USB_CDC_MDLM_TYPE:
			if (desc) {
				dev_dbg(&intf->dev, "extra MDLM\n");
				goto bad_desc;
			}
			desc = (void *) buf;
			if (desc->bLength != sizeof *desc) {
				dev_dbg(&intf->dev, "MDLM len %u\n",
					desc->bLength);
				goto bad_desc;
			}
			/* expect bcdVersion 1.0, ignore */
			if (memcmp(&desc->bGUID, blan_guid, 16) &&
			    memcmp(&desc->bGUID, safe_guid, 16)) {
				/* hey, this one might _really_ be MDLM! */
				dev_dbg(&intf->dev, "MDLM guid\n");
				goto bad_desc;
			}
			break;
		case USB_CDC_MDLM_DETAIL_TYPE:
			if (detail) {
				dev_dbg(&intf->dev, "extra MDLM detail\n");
				goto bad_desc;
			}
			detail = (void *) buf;
			switch (detail->bGuidDescriptorType) {
			case 0:			/* "SAFE" */
				if (detail->bLength != (sizeof *detail + 2))
					goto bad_detail;
				break;
			case 1:			/* "BLAN" */
				if (detail->bLength != (sizeof *detail + 3))
					goto bad_detail;
				break;
			default:
				goto bad_detail;
			}

			/* assuming we either noticed BLAN already, or will
			 * find it soon, there are some data bytes here:
			 *  - bmNetworkCapabilities (unused)
			 *  - bmDataCapabilities (bits, see below)
			 *  - bPad (ignored, for PADAFTER -- BLAN-only)
			 * bits are:
			 *  - 0x01 -- Zaurus framing (add CRC)
			 *  - 0x02 -- PADBEFORE (CRC includes some padding)
			 *  - 0x04 -- PADAFTER (some padding after CRC)
			 *  - 0x08 -- "fermat" packet mangling (for hw bugs)
			 * the PADBEFORE appears not to matter; we interop
			 * with devices that use it and those that don't.
			 */
			if ((detail->bDetailData[1] & ~0x02) != 0x01) {
				/* bmDataCapabilities == 0 would be fine too,
				 * but framing is minidriver-coupled for now.
				 */
bad_detail:
				dev_dbg(&intf->dev,
						"bad MDLM detail, %d %d %d\n",
						detail->bLength,
						detail->bDetailData[0],
						detail->bDetailData[2]);
				goto bad_desc;
			}

			/* same extra framing as for non-BLAN mode */
			dev->net->hard_header_len += 6;
			dev->rx_urb_size = dev->net->hard_header_len
					+ dev->net->mtu;
			break;
		}
next_desc:
		len -= buf [0];	/* bLength */
		buf += buf [0];
	}

	if (!desc || !detail) {
		dev_dbg(&intf->dev, "missing cdc mdlm %s%sdescriptor\n",
			desc ? "" : "func ",
			detail ? "" : "detail ");
		goto bad_desc;
	}

	/* There's probably a CDC Ethernet descriptor there, but we can't
	 * rely on the Ethernet address it provides since not all vendors
	 * bother to make it unique.  Likewise there's no point in tracking
	 * of the CDC event notifications.
	 */
	return usbnet_get_endpoints(dev, intf);

bad_desc:
	dev_info(&dev->udev->dev, "unsupported MDLM descriptors\n");
	return -ENODEV;
}

static const struct driver_info	bogus_mdlm_info = {
	.description =	"pseudo-MDLM (BLAN) device",
	.flags =	FLAG_POINTTOPOINT | FLAG_FRAMING_Z,
	.check_connect = always_connected,
	.tx_fixup =	zaurus_tx_fixup,
	.bind =		blan_mdlm_bind,
};

/* MOTOMAGX-specific driver_info: sends Belcarra Vendor Requests asynchronously */
static int motomagx_blan_bind(struct usbnet *dev, struct usb_interface *intf)
{
	struct motomagx_config_work *mw;
	int ret;

	ret = blan_mdlm_bind(dev, intf);
	if (ret)
		return ret;

	/* Reject malformed module parameters before any vendor request:
	 * belcarra_encode_ip() would otherwise silently encode mistyped
	 * values (e.g. "192.167.16.2") and derail the phone's net-fd.
	 * The netdev stays up; only the IP configuration is skipped.
	 */
	if (!belcarra_ip_valid(device_ip) || !belcarra_ip_valid(host_ip) ||
	    !belcarra_ip_valid(subnet_mask)) {
		dev_err(&dev->udev->dev,
			"Belcarra config disabled: invalid ip parameters "
			"(device_ip=%s host_ip=%s subnet_mask=%s)\n",
			device_ip, host_ip, subnet_mask);
		return 0;
	}

	mw = kzalloc(sizeof(*mw), GFP_KERNEL);
	if (!mw) {
		dev_err(&dev->udev->dev, "Failed to allocate motomagx_config_work\n");
		return -ENOMEM;
	}

	mw->dev = dev;
	INIT_DELAYED_WORK(&mw->dwork, motomagx_config_work_func);
	
	/* Save pointer so unbind can cancel it */
	dev->data[1] = (unsigned long)mw;

	/* Execute the config sequence in a background worker thread instantly.
	 * The belcarra_configure_device function contains its own internal delays
	 * to properly handshake with the phone's gadget driver, but doing it inside
	 * delayed_work prevents blocking the main USB hub enumeration thread.
	 */
	schedule_delayed_work(&mw->dwork, 0);

	return 0;
}

static void motomagx_blan_unbind(struct usbnet *dev, struct usb_interface *intf)
{
	struct motomagx_config_work *mw = (struct motomagx_config_work *)dev->data[1];

	if (mw) {
		cancel_delayed_work_sync(&mw->dwork);
		kfree(mw);
		dev->data[1] = 0;
	}
	
	/* blan_mdlm_bind has no unbind counterpart in bogus_mdlm_info,
	 * so we don't need to call anything else.
	 */
}

static const struct driver_info	motomagx_mdlm_info = {
	.description =	"Motorola MOTOMAGX/EZX pseudo-MDLM (BLAN) device",
	.flags =	FLAG_POINTTOPOINT | FLAG_FRAMING_Z,
	.check_connect = always_connected,
	.tx_fixup =	zaurus_tx_fixup,
	.bind =		motomagx_blan_bind,
	.unbind =	motomagx_blan_unbind,
};

static const struct usb_device_id	products [] = {
#define	ZAURUS_MASTER_INTERFACE \
	.bInterfaceClass	= USB_CLASS_COMM, \
	.bInterfaceSubClass	= USB_CDC_SUBCLASS_ETHERNET, \
	.bInterfaceProtocol	= USB_CDC_PROTO_NONE

#define ZAURUS_FAKE_INTERFACE \
	.bInterfaceClass	= USB_CLASS_COMM, \
	.bInterfaceSubClass	= USB_CDC_SUBCLASS_MDLM, \
	.bInterfaceProtocol	= USB_CDC_PROTO_NONE

/* SA-1100 based Sharp Zaurus ("collie"), or compatible. */
{
	.match_flags	=   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8004,
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_STRONGARM_INFO,
},

/* PXA-2xx based models are also lying-about-cdc.  If you add any
 * more devices that claim to be CDC Ethernet, make sure they get
 * added to the blacklist in cdc_ether too.
 *
 * NOTE:  OpenZaurus versions with 2.6 kernels won't use these entries,
 * unlike the older ones with 2.4 "embedix" kernels.
 */
{
	.match_flags	=   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8005,	/* A-300 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
}, {
	.match_flags	=   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8005,	/* A-300 */
	ZAURUS_FAKE_INTERFACE,
	.driver_info = (unsigned long)&bogus_mdlm_info,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8006,	/* B-500/SL-5600 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8006,	/* B-500/SL-5600 */
	ZAURUS_FAKE_INTERFACE,
	.driver_info = (unsigned long)&bogus_mdlm_info,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
	          | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8007,	/* C-700 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
			  | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x8007,	/* C-700 */
	ZAURUS_FAKE_INTERFACE,
	.driver_info = (unsigned long)&bogus_mdlm_info,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
		 | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor               = 0x04DD,
	.idProduct              = 0x9031,	/* C-750 C-760 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
}, {
	/* C-750/C-760/C-860/SL-C3000 PDA in MDLM mode */
	USB_DEVICE_AND_INTERFACE_INFO(0x04DD, 0x9031, USB_CLASS_COMM,
			USB_CDC_SUBCLASS_MDLM, USB_CDC_PROTO_NONE),
	.driver_info = (unsigned long) &bogus_mdlm_info,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
		 | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor               = 0x04DD,
	.idProduct              = 0x9032,	/* SL-6000 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
			    | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor		= 0x04DD,
	.idProduct		= 0x9032,	/* SL-6000 */
	ZAURUS_FAKE_INTERFACE,
	.driver_info = (unsigned long)&bogus_mdlm_info,
}, {
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
		 | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor               = 0x04DD,
	/* reported with some C860 units */
	.idProduct              = 0x9050,	/* C-860 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = ZAURUS_PXA_INFO,
},
{
	/* Motorola EZX phones: ROKR E6/E6e/E6tv, MING A1200/A1200i/A1200e/A1200r/A1200w, A1600 */
	/* EZX also uses Belcarra BLAN and requires Vendor Request for device-side IP */
	USB_DEVICE_AND_INTERFACE_INFO(0x22b8, 0x6027, USB_CLASS_COMM,
			USB_CDC_SUBCLASS_MDLM, USB_CDC_PROTO_NONE),
	.driver_info = (unsigned long) &motomagx_mdlm_info,
}, {
	/* Motorola MOTOMAGX phones (Modem&Tools mode) */
	/* V8, Z6, Z6W, U9, ZN5, E8, EM30, EM35, VE66, Tundra, R1 */
	USB_DEVICE_AND_INTERFACE_INFO(0x22b8, 0x6425, USB_CLASS_COMM,
			USB_CDC_SUBCLASS_MDLM, USB_CDC_PROTO_NONE),
	.driver_info = (unsigned long) &motomagx_mdlm_info,
}, {
	/* Motorola MOTOMAGX phones (Modem mode - BLAN only) */
	/* V8, Z6, Z6W, U9, ZN5, E8, EM30, EM35, VE66, Tundra, R1 */
	USB_DEVICE_AND_INTERFACE_INFO(0x22b8, 0x6424, USB_CLASS_COMM,
			USB_CDC_SUBCLASS_MDLM, USB_CDC_PROTO_NONE),
	.driver_info = (unsigned long) &motomagx_mdlm_info,
},

/* Olympus has some models with a Zaurus-compatible option.
 * R-1000 uses a FreeScale i.MXL cpu (ARMv4T)
 */
{
	.match_flags    =   USB_DEVICE_ID_MATCH_INT_INFO
		 | USB_DEVICE_ID_MATCH_DEVICE,
	.idVendor               = 0x07B4,
	.idProduct              = 0x0F02,	/* R-1000 */
	ZAURUS_MASTER_INTERFACE,
	.driver_info = OLYMPUS_MXL_INFO,
},

/* Logitech Harmony 900 - uses the pseudo-MDLM (BLAN) driver */
{
	USB_DEVICE_AND_INTERFACE_INFO(0x046d, 0xc11f, USB_CLASS_COMM,
			USB_CDC_SUBCLASS_MDLM, USB_CDC_PROTO_NONE),
	.driver_info = (unsigned long) &bogus_mdlm_info,
},
	{ },		// END
};
MODULE_DEVICE_TABLE(usb, products);

static struct usb_driver zaurus_driver = {
	.name =		"zaurus",
	.id_table =	products,
	.probe =	usbnet_probe,
	.disconnect =	usbnet_disconnect,
	.suspend =	usbnet_suspend,
	.resume =	usbnet_resume,
	.disable_hub_initiated_lpm = 1,
};

module_usb_driver(zaurus_driver);

MODULE_AUTHOR("Pavel Machek, David Brownell");
MODULE_DESCRIPTION("Sharp Zaurus PDA, Motorola MOTOMAGX/EZX, and compatible products");
MODULE_LICENSE("GPL");
