#!/bin/sh
# shellcheck disable=SC2154
# Refuse instead of reporting a fake success. On the only supported firmware
# (74.00.324), sm.conf and sm_WCP.conf already ship tranlogo, quicktranlogo
# and exitlogo with autorun="no", and svcjcinativeguictrl spawns splashplayer
# on demand: flipping the service entry does not control the animation at
# all. No splashplayer redesign has been validated on hardware, so there is
# nothing safe to apply here.
die "53-skip-startup-animation cannot skip the animation on 74.00.324: tranlogo already ships autorun=\"no\" and splashplayer is spawned on demand by svcjcinativeguictrl; no replacement is validated on hardware"
