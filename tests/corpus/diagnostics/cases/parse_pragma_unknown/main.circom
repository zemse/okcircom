pragma foo;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
