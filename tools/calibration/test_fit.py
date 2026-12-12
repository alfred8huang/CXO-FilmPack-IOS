import unittest
from fit import *

class TestFit(unittest.TestCase):
    def test_known_matrix(self):
        m=np.array([[1.03,-.03,0],[0,1.02,-.02],[-.01,.03,.98]])
        rgb=np.random.default_rng(12).uniform(.08,.44,(24,3))
        rgb[18:]=np.array([.85,.55,.36,.20,.12,.03])[:,None]
        target=render(rgb,m,.08)
        a,b=fit(rgb,target,gray=np.arange(24)>=18)
        self.assertLess(np.max(abs(a-m)),.001)
        self.assertLess(abs(b-.08),.001)
        self.assertTrue(np.array_equal(render(rgb[:1]+1,m),render(rgb[:1]+1)))
    def test_degenerate(self):
        with self.assertRaises(ValueError):
            fit(np.full((24,3),.2),np.full((24,3),.2))

if __name__=='__main__': unittest.main()
