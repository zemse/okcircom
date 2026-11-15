pragma circom 2.0.0;
template A() {
    var i = 0;
    ++i;
    --i;
    ++i.j[2];
}
component main = A();
