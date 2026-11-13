pragma circom 2.2.3;

// Main bus-array inputs: qualified (`b[1].y`), whole (`b`) and aliased input names.
bus Point() {
    signal x;
    signal y[2];
}

template BusInputs() {
    input Point() b[2];
    signal input k;
    signal output o;
    o <== b[0].x * b[1].y[1] + b[0].y[0] + b[1].x + b[0].y[1] + b[1].y[0] + k;
}

component main = BusInputs();
