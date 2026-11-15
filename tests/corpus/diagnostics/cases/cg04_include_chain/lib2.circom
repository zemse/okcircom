include "lib1.circom";

template W() {
    signal input a;
    signal output o;
    component l = L();
    l.a <== a;
    o <== l.o;
}
