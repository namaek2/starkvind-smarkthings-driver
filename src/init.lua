-- IKEA STARKVIND SmartThings Edge Driver
-- Fan control + PM2.5 (fineDustSensor / fineDustHealthConcern) + filter status
--
-- Zigbee details (cross-checked against zigbee-herdsman-converters src/lib/ikea.ts):
--   Manufacturer-specific cluster 0xFC7D, mfg code 0x117C (IKEA of Sweden), endpoint 1.
--   All reads/writes/reporting configs on this cluster MUST carry the mfg code
--   in the ZCL header, otherwise the device answers UNSUPPORTED_ATTRIBUTE.
--
--   0x0000 filterRunTime   Uint32  minutes
--   0x0001 replaceFilter   Uint8   1 = replace
--   0x0002 filterLifeTime  Uint32  minutes (259200 = 6 months)
--   0x0003 controlPanelLight Boolean (0 = LED on, 1 = LED off)
--   0x0004 particulateMatter25Measurement Uint16 ug/m3, 0xFFFF = no measurement
--   0x0005 childLock       Boolean (1 = locked)
--   0x0006 fanMode         Uint8   0 = off, 1 = auto, 10..50 = manual 1..9 (raw = speed*5+5)
--   0x0007 fanSpeed        Uint8   current actual speed, same encoding, 0 when idle
--   0x0008 deviceRunTime   Uint32  minutes

local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local data_types = require "st.zigbee.data_types"
local cluster_base = require "st.zigbee.cluster_base"
local device_management = require "st.zigbee.device_management"
local log = require "log"

local PURIFIER_CLUSTER = 0xFC7D
local IKEA_MFG_CODE = 0x117C

local ATTR = {
  FILTER_RUN_TIME  = 0x0000,
  REPLACE_FILTER   = 0x0001,
  FILTER_LIFE_TIME = 0x0002,
  LED_DISABLE      = 0x0003,
  PM25             = 0x0004,
  CHILD_LOCK       = 0x0005,
  FAN_MODE         = 0x0006,
  FAN_SPEED        = 0x0007,
  DEVICE_RUN_TIME  = 0x0008,
}

local PM25_UNKNOWN = 0xFFFF
local DEFAULT_FILTER_LIFETIME = 259200 -- minutes (6 months)

--------------------------------------------------------------------------
-- helpers
--------------------------------------------------------------------------

local function read_attr(device, attr_id)
  device:send(cluster_base.read_manufacturer_specific_attribute(
    device, PURIFIER_CLUSTER, attr_id, IKEA_MFG_CODE))
end

local function write_attr(device, attr_id, dt, value)
  device:send(cluster_base.write_manufacturer_specific_attribute(
    device, PURIFIER_CLUSTER, attr_id, IKEA_MFG_CODE, dt, value))
end

-- cluster_base.configure_reporting builds a plain ZCL ConfigureReporting;
-- flag the header mfg-specific afterwards (same trick the lua libs use
-- internally for read/write_manufacturer_specific_attribute).
local function configure_mfg_reporting(device, attr_id, dt, min_int, max_int, change)
  local msg = cluster_base.configure_reporting(
    device,
    data_types.ClusterId(PURIFIER_CLUSTER),
    data_types.AttributeId(attr_id),
    data_types.ZigbeeDataType(dt.ID),
    min_int,
    max_int,
    change
  )
  msg.body.zcl_header.frame_ctrl:set_mfg_specific()
  msg.body.zcl_header.mfg_code = data_types.validate_or_build_type(
    IKEA_MFG_CODE, data_types.Uint16, "mfg_code")
  device:send(msg)
end

local function raw_to_speed(raw)
  if raw == nil or raw < 10 then return 0 end
  return math.floor((raw - 5) / 5)  -- 10 -> 1 ... 50 -> 9
end

local function speed_to_raw(speed)
  if speed == nil or speed <= 0 then return 0 end
  if speed > 9 then speed = 9 end
  return speed * 5 + 5              -- 1 -> 10 ... 9 -> 50
end

-- Rough EU-AQI style banding, same spirit as zigbee2mqtt's air_quality
local function pm25_to_health_concern(pm25)
  local hc = capabilities.fineDustHealthConcern.fineDustHealthConcern
  if pm25 <= 10 then return hc.good()
  elseif pm25 <= 25 then return hc.moderate()
  elseif pm25 <= 50 then return hc.slightlyUnhealthy()
  elseif pm25 <= 75 then return hc.unhealthy()
  elseif pm25 <= 100 then return hc.veryUnhealthy()
  else return hc.hazardous()
  end
end

--------------------------------------------------------------------------
-- zigbee attribute handlers
--------------------------------------------------------------------------

local function pm25_handler(driver, device, value, zb_rx)
  local pm25 = value.value
  if pm25 == nil or pm25 == PM25_UNKNOWN then
    -- fan off / sensor warming up: no valid measurement, don't emit a number
    device:emit_event(capabilities.fineDustHealthConcern.fineDustHealthConcern.unknown())
    return
  end
  device:emit_event(capabilities.fineDustSensor.fineDustLevel(
    { value = pm25, unit = "\u{03BC}g/m^3" }))
  device:emit_event(pm25_to_health_concern(pm25))
end

local function fan_mode_handler(driver, device, value, zb_rx)
  local raw = value.value or 0
  if raw == 0 then
    device:emit_event(capabilities.switch.switch.off())
    device:emit_event(capabilities.fanSpeed.fanSpeed(0))
  else
    device:emit_event(capabilities.switch.switch.on())
    if raw >= 10 then
      device:emit_event(capabilities.fanSpeed.fanSpeed(raw_to_speed(raw)))
    end
    -- raw == 1 (auto): actual speed arrives via ATTR.FAN_SPEED reports
  end
end

local function fan_speed_handler(driver, device, value, zb_rx)
  device:emit_event(capabilities.fanSpeed.fanSpeed(raw_to_speed(value.value)))
end

local function filter_life_time_handler(driver, device, value, zb_rx)
  device:set_field("filter_life_time", value.value, { persist = true })
end

local function filter_run_time_handler(driver, device, value, zb_rx)
  local minutes = value.value or 0
  local lifetime = device:get_field("filter_life_time") or DEFAULT_FILTER_LIFETIME
  if minutes >= lifetime then
    device:emit_event(capabilities.filterStatus.filterStatus.replace())
  else
    device:emit_event(capabilities.filterStatus.filterStatus.normal())
  end
end

local function replace_filter_handler(driver, device, value, zb_rx)
  if (value.value or 0) ~= 0 then
    device:emit_event(capabilities.filterStatus.filterStatus.replace())
  end
end

--------------------------------------------------------------------------
-- capability command handlers
--------------------------------------------------------------------------

local function sync_fan_state(device)
  device.thread:call_with_delay(2, function()
    read_attr(device, ATTR.FAN_MODE)
    read_attr(device, ATTR.FAN_SPEED)
  end)
end

local function handle_on(driver, device, command)
  write_attr(device, ATTR.FAN_MODE, data_types.Uint8, 1)  -- auto
  device:emit_event(capabilities.switch.switch.on())
  sync_fan_state(device)
end

local function handle_off(driver, device, command)
  write_attr(device, ATTR.FAN_MODE, data_types.Uint8, 0)
  device:emit_event(capabilities.switch.switch.off())
  device:emit_event(capabilities.fanSpeed.fanSpeed(0))
end

local function handle_set_fan_speed(driver, device, command)
  local raw = speed_to_raw(command.args.speed)
  write_attr(device, ATTR.FAN_MODE, data_types.Uint8, raw)
  if raw == 0 then
    device:emit_event(capabilities.switch.switch.off())
    device:emit_event(capabilities.fanSpeed.fanSpeed(0))
  else
    device:emit_event(capabilities.switch.switch.on())
    device:emit_event(capabilities.fanSpeed.fanSpeed(raw_to_speed(raw)))
  end
end

local function do_refresh(driver, device, command)
  read_attr(device, ATTR.PM25)
  read_attr(device, ATTR.FAN_MODE)
  read_attr(device, ATTR.FAN_SPEED)
  read_attr(device, ATTR.FILTER_LIFE_TIME)
  read_attr(device, ATTR.FILTER_RUN_TIME)
end

--------------------------------------------------------------------------
-- lifecycle
--------------------------------------------------------------------------

local function do_configure(driver, device, event, args)
  device:send(device_management.build_bind_request(
    device, PURIFIER_CLUSTER, driver.environment_info.hub_zigbee_eui))

  -- PM2.5: report on >= 2 ug/m3 change, at most every 60 s, at least every 10 min
  configure_mfg_reporting(device, ATTR.PM25, data_types.Uint16, 60, 600, 2)
  configure_mfg_reporting(device, ATTR.FAN_MODE, data_types.Uint8, 1, 600, 1)
  configure_mfg_reporting(device, ATTR.FAN_SPEED, data_types.Uint8, 1, 600, 1)
  configure_mfg_reporting(device, ATTR.FILTER_RUN_TIME, data_types.Uint32, 3600, 21600, 60)

  do_refresh(driver, device)
end

local function device_init(driver, device)
  -- Fallback poll: keeps PM2.5 flowing even if the reporting config was
  -- never applied (e.g. device was switched to this driver without a
  -- doConfigure, or the binding got lost after a power cycle).
  device.thread:call_on_schedule(300, function()
    read_attr(device, ATTR.PM25)
  end, "starkvind_pm25_poll")
end

local function device_added(driver, device)
  device:emit_event(capabilities.fineDustHealthConcern.supportedFineDustValues(
    { "unknown", "good", "moderate", "slightlyUnhealthy", "unhealthy", "veryUnhealthy", "hazardous" }))
  do_refresh(driver, device)
end

local function info_changed(driver, device, event, args)
  if args == nil or args.old_st_store == nil then return end
  local old_prefs = args.old_st_store.preferences or {}
  local prefs = device.preferences or {}
  if prefs.childLock ~= old_prefs.childLock then
    write_attr(device, ATTR.CHILD_LOCK, data_types.Boolean, prefs.childLock and true or false)
  end
  if prefs.disableLed ~= old_prefs.disableLed then
    -- controlPanelLight: 0 = LED on, 1 = LED off
    write_attr(device, ATTR.LED_DISABLE, data_types.Boolean, prefs.disableLed and true or false)
  end
end

--------------------------------------------------------------------------
-- driver
--------------------------------------------------------------------------

local driver_template = {
  supported_capabilities = {
    capabilities.switch,
    capabilities.fanSpeed,
    capabilities.fineDustSensor,
    capabilities.fineDustHealthConcern,
    capabilities.filterStatus,
    capabilities.refresh,
  },
  zigbee_handlers = {
    attr = {
      [PURIFIER_CLUSTER] = {
        [ATTR.PM25] = pm25_handler,
        [ATTR.FAN_MODE] = fan_mode_handler,
        [ATTR.FAN_SPEED] = fan_speed_handler,
        [ATTR.FILTER_LIFE_TIME] = filter_life_time_handler,
        [ATTR.FILTER_RUN_TIME] = filter_run_time_handler,
        [ATTR.REPLACE_FILTER] = replace_filter_handler,
      },
    },
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_on,
      [capabilities.switch.commands.off.NAME] = handle_off,
    },
    [capabilities.fanSpeed.ID] = {
      [capabilities.fanSpeed.commands.setFanSpeed.NAME] = handle_set_fan_speed,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = do_refresh,
    },
  },
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    doConfigure = do_configure,
    driverSwitched = do_configure,
    infoChanged = info_changed,
  },
}

local starkvind_driver = ZigbeeDriver("ikea-starkvind-pm25", driver_template)
starkvind_driver:run()
