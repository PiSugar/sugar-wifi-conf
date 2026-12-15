//index.js
//获取应用实例

const regeneratorRuntime = require("../../lib/regenerator-runtime.js");
const utils = require("../../utils/util.js");
const UUID = require("../../lib/sugar-uuid.js");

const { ab2str, str2ab, buf2hex, apiAsync, hexCharCodeToStr } = utils;

const app = getApp();

Page({
  data: {
    piList: [],
  },
  showDetail(e) {
    wx.navigateTo({
      url:
        "/pages/detail/detail?deviceId=" +
        e.currentTarget.dataset.id +
        "&deviceName=" +
        e.currentTarget.dataset.name,
    });
  },
  openManual() {
    wx.navigateTo({
      url: "/pages/install/install",
    });
  },
  onLoad() {
    this.onDevicesFound = ({ devices }) => this.addDevices(devices);
    wx.onBluetoothDeviceFound(this.onDevicesFound);
    wx.startPullDownRefresh({
      success: function () {
        console.log("Enable Refresh");
      },
    });
  },
  onUnload() {
    wx.offBluetoothDeviceFound(this.onDevicesFound);
  },
  addDevices(devices) {
    const piList = this.data.piList.slice();
    for (const device of devices) {
      if (!device.deviceId) continue;
      const name = (device.localName || device.name || "").toLowerCase();
      const existing = piList.find((item) => item.deviceId === device.deviceId);
      if (!existing) {
        piList.push({ deviceId: device.deviceId, name: name || device.deviceId });
      } else if (name && existing.name === device.deviceId) {
        existing.name = name;
      }
    }
    this.setData({ piList });
    this.getCacheNames();
  },
  onPullDownRefresh: async function () {
    console.log("refresh");
    wx.stopPullDownRefresh();
    let openResult = await apiAsync("openBluetoothAdapter");
    console.log(openResult);
    let userSetting = await apiAsync("getSetting");
    console.log(userSetting);
    if (
      openResult.errMsg.indexOf("fail") > 0 &&
      openResult.errMsg.indexOf("fail already opened") < 0
    ) {
      wx.showModal({
        title: "蓝牙无法使用",
        content: "请确保手机蓝牙已经开启。",
        success(res) {
          if (res.confirm) {
            console.log("用户点击确定");
          } else if (res.cancel) {
            console.log("用户点击取消");
          }
        },
      });
    }
    const connected = await apiAsync("getConnectedBluetoothDevices", {
      services: [UUID.SERVICE_ID],
    });
    if (connected.devices) this.addDevices(connected.devices);
    let discoverResult = await apiAsync("startBluetoothDevicesDiscovery", {
      services: [UUID.SERVICE_ID],
    });
    console.log(discoverResult.errMsg);
  },
  onShow: async function () {
    console.log("show");
    wx.showShareMenu({
      withShareTicket: true,
    });
    this.getCacheNames();
  },
  getCacheNames() {
    let piList = this.data.piList.map((item) => {
      let cacheName = item.name;
      try {
        cacheName = wx.getStorageSync("name-" + item.deviceId);
      } catch (e) {
        // Do something when catch error
      }
      item.name = cacheName ? cacheName : item.name;
      return item;
    });
    this.setData({
      piList: piList,
    });
  },
});
