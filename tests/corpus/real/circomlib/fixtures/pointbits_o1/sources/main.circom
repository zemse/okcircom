pragma circom 2.0.0;

include "circuits/pointbits.circom";

template Loopback() {
    signal input in[2];
    signal output out[2];
    component p2b = Point2Bits_Strict();
    component b2p = Bits2Point_Strict();
    p2b.in <== in;
    b2p.in <== p2b.out;
    out <== b2p.out;
}

component main = Loopback();
