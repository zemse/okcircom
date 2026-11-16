pragma circom 2.2.3;
template A() {
    signal input a;
    assert(1 == 2);
}
template B() {
    signal input a;
    assert(3 == 4);
}
template M() {
    signal input a;
    component x = A();
    x.a <== a;
    component y = B();
    y.a <== a;
}
component main = M();
