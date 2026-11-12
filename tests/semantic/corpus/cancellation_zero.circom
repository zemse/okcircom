pragma circom 2.2.3;

template CancellationZero() {
    signal input a;
    signal input b;
    signal output o[6];
    o[0] <== a + b - b;
    o[1] <== (a - a) * b + 7;
    o[2] <== a * (b + 0 * a) + 0;
    o[3] <== 0 * a + b;
    o[4] <== a * b;
    a * b === o[4];
    a - a === 0;
    o[5] <== (a + b) * (a - b) + b * 0;
}

component main = CancellationZero();
