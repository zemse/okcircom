pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var h = 10944121435919637611123202872628637544274182200208017171849102093287904247808;
    assert(h + 1 < 0);
    c <== a;
}

component main = T();
