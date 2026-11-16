pragma circom 2.2.3;
template C() {
    signal input a;
    signal output o;
    var y[3];
    y = [1, 2];
    o <== a;
}
template M() {
    signal input a;
    signal output o;
    component c = C();
    c.a <== a;
    var z[2];
    z = [1, 2, 3];
    o <== c.o;
    assert(z[0] == 2);
}
component main = M();
