pragma circom 2.2.3;

// A public array of bus inputs of main, passed whole to component bus inputs.
bus Coord() {
    signal lat;
    signal lng;
}

bus Trip(n) {
    Coord stops[n];
    signal fare;
}

template Check(n) {
    Trip(n) input trip;
    signal input bias;
    Coord output last;
    signal output cost;
    last <== trip.stops[n - 1];
    signal acc[n];
    acc[0] <== trip.stops[0].lat * trip.stops[0].lng;
    for (var i = 1; i < n; i++) acc[i] <== acc[i - 1] + trip.stops[i].lat * trip.stops[i].lng;
    cost <== acc[n - 1] + trip.fare + bias;
}

template BusMainArrays() {
    Trip(3) input trips[2];
    signal input bias;
    Coord output ends[2];
    signal output total;
    component c[2];
    for (var i = 0; i < 2; i++) {
        c[i] = Check(3);
        c[i].trip <== trips[i];
        c[i].bias <== bias;
    }
    ends[0] <== c[0].last;
    ends[1].lng <== c[1].last.lng;
    ends[1].lat <== c[1].last.lat;
    total <== c[0].cost + c[1].cost;
}

component main {public [trips]} = BusMainArrays();
