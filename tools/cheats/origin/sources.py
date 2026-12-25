"""Where the app downloads each origin source, at the revision the catalogue
was built from. Every file is verified by the SHA-256 the manifest lists for
it, so a host that serves other bytes is refused, never trusted.

  raw:     URL template of one file, `{path}` being its path in the source.
  archive: optional single download holding every file (a GitHub tarball of
           the pinned commit, top folder stripped), used when a bulk install
           needs many files of the source.
  bundle:  the source is one archive (zip) whose members recipes read.
"""

GITHUB_RAW = 'https://raw.githubusercontent.com/{repo}/{commit}/{{path}}'
GITHUB_TARBALL = 'https://codeload.github.com/{repo}/tar.gz/{commit}'


def github(repo, commit, archive=False):
    origin = {'raw': GITHUB_RAW.format(repo=repo, commit=commit), 'revision': commit}
    if archive:
        origin['archive'] = GITHUB_TARBALL.format(repo=repo, commit=commit)
    return origin


ORIGINS = {
    'geckoarchive': github('SpaceXCheeseWheel/GeckoArchive', 'd465c2190d32f954056dd1e6ba68a2ec3fc588ff', True),
    'duckstation': github('duckstation/chtdb', '8b2f1dd257ab9130d16b72e0caeb5a07af8bcbdc', True),
    'cwcheat': github('Saramagrean/CWCheat-Database-Plus-', '40f6c429be63a4a3659284746b0d77d05caee837'),
    'lunamoo': github('LunaMoo/PPSSPP_workarounds', '1355bb338d4a1985aae043f674a070ef99c49524'),
    'shadow_pnach478': github('shadowninja826/pcsx2_pnach_cheats', '56d328be4c4f048896788f8203703b822656b768', True),
    'pal_pnach478': github('complicatiion/pcsx2_europe_cheats_collection', '9886a7a771e38d7ba65cf5826544ddc846d78b55'),
    'yuki_pnach478': github('YukiXXL/PS2-modding', 'bf079d98cc6a820643ab08598b1c3d3df6a9d960'),
    'weed_sheet': github('zzamizz/weed-sheet', '7dedab5f6ca43beff14a0f5fac6d353337d62b06'),
    'fbneo': github('finalburnneo/FBNeo-cheats', '084b13ed7a4d437614a2bf47664cc567ac9dcdef', True),
    'mister': github('MiSTer-devel/Cheats_MiSTer', '56eb5194c6a6c4a718ac0f67a93c498a7a7a4760', True),
    'dillonhafer_xml': {
        'raw': 'https://gist.githubusercontent.com/dillonhafer/8399eb1926e2af9164470ad45da67a57/raw/'
               '6bacdb08bb984bc6bc4d27727e89fdba4a926171/{path}',
        'revision': '6bacdb08bb984bc6bc4d27727e89fdba4a926171'},
    'psxdatacenter_v2_478': {
        'bundle': 'https://psxdatacenter.com/psx2/downloads2/PS2%20Cheats%20Pack%20New%20Pnach%20Format%20v.2.0%20for%20PCSX2.zip',
        'revision': 'v2.0-downloaded-2026-10-18'},
    'mighty_mo': {
        'bundle': 'https://github.com/mightymo77/MightyMos-Cheat-Code-Pack/releases/download/v2025-08-08/'
                  'Mighty.Mo.s.Cheat.Code.Pack.2025-08-08.zip',
        'revision': 'v2025-08-08'},
    'delta_workbook': {
        'bundle': 'https://drive.usercontent.google.com/uc?id=1B2QpnOlYr1ZS91lTS776NVrnUnHeUYIi&export=download',
        'revision': 'sha256:12f8cd5859570e3e8b03b9847ff0d32273f9ae912dca3d7b700b24e77cad5787'},
    'cwcheat_202612': github('Saramagrean/CWCheat-Database-Plus-', 'c8578fc0097b25f8c0b47e86f3a88176d9a96240'),
    'mister_202612': github('MiSTer-devel/Cheats_MiSTer', 'ba9d34130bbd63b0f550aedd740ae42c3db51312', True),
    'tlin_psp43_202612': github('TLin-Y/ppsspp-cheat-db-4-3-ratio-patch', 'd17212607d3a4c1c9b73d23944872145e3c3c923'),
    'fbneo_202612': github('finalburnneo/FBNeo-cheats', 'c72c882746580b38d8e93da27bbc41999024c08f', True),
    'weed_sheet_202612': github('zzamizz/weed-sheet', 'f86cd3025c0e58d0649cbea81a73d10222484b2b'),
    'duckstation_202612': github('duckstation/chtdb', '9e5b52552f85520a7bbf5a79757b981109859d65', True),
    'ps2_widescreen_db_202612exp': github('PS2-Widescreen/pnach-DB', '91902dd63b67b7c8e2fcdf71b165b8e21f415346', True),
    'apelfactory_psp_202612exp': github('ApelFactory/ppsspp-psp-cheatdb', 'a0caf4c7e151e813781730046e46dabd815294e3'),
    'theadmiester_ps2_202612exp': github('TheAdmiester/PCSX2-Cheats', '7a013d76be1906fb1a2dd9ca39d4e295861ac0fb', True),
    'scottadkin_gt3_202612exp': github('scottadkin/Gran-Turismo-3-PAL-pnach', '497100ec3e08c86dd882792f6be6007c75d838b0', True),
    'vcx33_ffx_202612exp': github('vcx33/Final-Fantasy-X-International-Cheat-Codes-PCSX2', 'e6df94ea260114b189212542ba0da42414a0d5f9', True),
    'ike9000e_ps2_202612exp': github('ike9000e/game-patches-or-codes', '9c53fbe4f94d8a868a5fc12ad7396a7e982d33b7', True),
    'pcsx2_patches_202612exp': github('PCSX2/pcsx2_patches', '1b2f9080d45ea626df84b818bcedf23c6edd635b', True),
    'peterdelta_ps2_202612exp': github('PeterDelta/PCSX2', '194eef5240771dde6cb91dbbae8550b1020033ad', True),
    'gabominated_ps2_202612exp': github('Gabominated/PCSX2', '5256e328979c88ee922157c94485872c7e12f072', True),
    'nethersx2_ps2_202612exp': github('Saramagrean/NetherSX2-cheats', '52187122e0adf73a50869b52ce9143e878ab4129', True),
    'eszuri_ps2_202612exp': github('Eszuri/CHEAT_GAME_PS2', 'e61c38692f450e7b4c4c3e00cc9dd07178b0cfa3', True),
    'yuki_pnach_202612exp': github('YukiXXL/PS2-modding', '942820d901bfeb0180ae6a9efd9692290b04df31', True),
    'smoker1_ra_202612exp2': github('Smoker1/RetroArch-174-and-above-Cheats', 'd07b731562d3a68d089dc0a1ba62311b65a1d312', True),
    'darkphoenix_psx_202612exp2': github('darkphoenixfox/retroarch_cheats_psx', '200bbe54a3c3b34f03bf74b54e2b2b85e55b2f0b', True),
}
