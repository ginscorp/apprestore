"""Invented battery cases; values and identifiers are unrelated to real devices."""
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from battery import normalize, read_power_source
class BatteryChecks(unittest.TestCase):
 def test_synthetic_shape_and_no_serial(self):
  row=normalize({'AppleRawMaxCapacity':2873,'AppleRawCurrentCapacity':2011,'MaxCapacity':93,'CurrentCapacity':70,'DesignCapacity':3217,'CycleCount':147,'Temperature':2713,'Voltage':3875,'InstantAmperage':-173,'Serial':'SYNTHETIC_SERIAL','OtherPrivate':'CANARY'})
  self.assertEqual(row['full_mah'],2873);self.assertEqual(row['temperature_c'],27.13);self.assertAlmostEqual(row['power_w'],-0.670375);self.assertEqual(len(row['pack_hash']),64);self.assertNotIn('CANARY',str(row));self.assertNotIn('SYNTHETIC_SERIAL',str(row))
 def test_percent_never_becomes_capacity(self):
  row=normalize({'MaxCapacity':93,'CurrentCapacity':47});self.assertIsNone(row['full_mah']);self.assertIsNone(row['design_mah'])
 def test_mac_nested_and_preference(self):
  row=normalize({'BatteryData':{'FullChargeCapacity':4721,'NominalChargeCapacity':4653,'DesignCapacity':5109,'AppleRawCurrentCapacity':3187},'CycleCount':71})
  self.assertEqual(row['full_mah'],4721);self.assertEqual(row['full_source'],'BatteryData.FullChargeCapacity');self.assertIsNone(row['temperature_c'])
 def test_signed_current_and_bad_data(self):
  row=normalize({'InstantAmperage':2**64-137,'Voltage':3750,'Temperature':float('nan'),'DesignCapacity':True,'AppleRawMaxCapacity':-1});self.assertEqual(row['current_ma'],-137);self.assertEqual(row['power_w'],-0.51375);self.assertIsNone(row['temperature_c']);self.assertIsNone(row['design_mah']);self.assertIsNone(row['full_mah'])
 def test_lifetime_units_and_missing_values(self):
  from battery import lifetime_values
  row=lifetime_values({'MinimumTemperature':-17,'MaximumTemperature':427,'AverageTemperature':263,'TotalOperatingTime':713,'MaximumDischargeCurrent':-1873,'TemperatureSamples':47,'Secret':'CANARY'})
  self.assertEqual((row['min_temp_c'],row['max_temp_c'],row['average_temp_c']),(-1.7,42.7,26.3));self.assertEqual(row['operating_hours'],713);self.assertEqual(row['max_discharge_ma'],-1873);self.assertNotIn('CANARY',str(row));self.assertIsNone(lifetime_values(None));self.assertIsNone(lifetime_values({'TotalOperatingTime':True})['operating_hours'])
 def test_invalid_nested_and_inverted_temperature(self):
  from battery import lifetime_values
  self.assertIsNone(normalize({'BatteryData':None})['full_mah']);self.assertIsNone(lifetime_values({'MinimumTemperature':500,'MaximumTemperature':100})['min_temp_c'])

class USBChargeChecks(unittest.IsolatedAsyncioTestCase):
 async def read(self, reported, fallback, pack=None):
  class Diagnostics:
   def __init__(self, _):pass
   async def __aenter__(self):return self
   async def __aexit__(self, *_):pass
   async def get_battery(self):
    if isinstance(reported,Exception):raise reported
    return reported
   async def ioregistry(self, *, ioclass):
    if ioclass!='AppleSmartBatteryPack':raise AssertionError(ioclass)
    if isinstance(pack,Exception):raise pack
    return pack
  getter=AsyncMock(side_effect=fallback) if isinstance(fallback,Exception) else AsyncMock(return_value=fallback)
  phone=SimpleNamespace(get_value=getter)
  with patch.dict('sys.modules',{'pymobiledevice3.services.diagnostics':SimpleNamespace(DiagnosticsService=Diagnostics)}):
   _,reading,source=await read_power_source(phone)
  return reading,getter,source

 async def test_old_percent_preserved_without_extra_read(self):
  reading,getter,_=await self.read({'CurrentCapacity':60,'MaxCapacity':100},87)
  self.assertEqual(reading['charge_percent'],60)
  getter.assert_not_awaited()

 async def test_diagnostics_missing_percent_or_unavailable(self):
  for report in ({'CycleCount':10}, OSError()):
   with self.subTest(report=report):
    reading,getter,_=await self.read(report,87)
    self.assertEqual(reading['charge_percent'],87)
    self.assertIsNone(reading['full_mah'])
    getter.assert_awaited_once_with(domain='com.apple.mobile.battery',key='BatteryCurrentCapacity')

 async def test_missing_and_invalid_values(self):
  for invalid in (101,True,'87',OSError()):
   reading,_,_=await self.read({},invalid)
   self.assertEqual(reading,{})
  reading,_,_=await self.read({'CurrentCapacity':30,'MaxCapacity':2500},0)
  self.assertEqual(reading['charge_percent'],0)

 async def test_temperature_from_battery_pack_on_newer_ios(self):
  reading,getter,source=await self.read({'CurrentCapacity':100},None,{'BatteryData':{'Temperature':3169,'Serial':'PRIVATE'}})
  self.assertAlmostEqual(reading['temperature_c'],31.69)
  self.assertEqual(source,'AppleSmartBatteryPack.BatteryData.Temperature')
  self.assertNotIn('PRIVATE',str(reading))
  getter.assert_not_awaited()

 async def test_normal_temperature_and_failed_pack_read(self):
  reading,_,source=await self.read({'Temperature':3001,'CurrentCapacity':45},None,{'BatteryData':{'Temperature':5123}})
  self.assertAlmostEqual(reading['temperature_c'],30.01)
  self.assertEqual(source,'IOPMPowerSource.Temperature')
  reading,_,source=await self.read({'CurrentCapacity':45},None,OSError())
  self.assertEqual(reading['charge_percent'],45)
  self.assertIsNone(reading['temperature_c'])
  self.assertIsNone(source)
